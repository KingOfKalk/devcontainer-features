#!/usr/bin/env bash
# Host-side tests of the firewall feature, run by the CI job "host" once per
# architecture (needs Docker and the devcontainer CLI). They cover what
# "devcontainer features test" cannot express:
# - start on a user-defined network (Docker's embedded DNS 127.0.0.11 as
#   upstream) in policy deny, the start gate, a restart and a second run of
#   the entrypoint in place (resolv.conf already points to dnsmasq), a
#   switch to the default bridge and back (the upstreams are re-read)
# - dnsmasq killed as root: DNS fails closed (nothing reaches 127.0.0.11), a
#   second run of the entrypoint recovers
# - only dnsmasq reaches 127.0.0.11 (root is redirected to dnsmasq); a ready
#   marker of an earlier start is not accepted
# - fail closed: (a) without NET_ADMIN the container stops within 15 s;
#   (b) with a broken dnsmasq it keeps running in lock-down (no outbound
#   TCP, no DNS via 127.0.0.11, no ready marker, wait-ready.sh fails);
#   (c) a failure in a running container stops its dnsmasq and locks down
# - (d) docker-in-docker (mcr base image + docker-in-docker:4): connections
#   from sibling containers to a nested container's published port follow
#   the ingress rules, in egress allow and in egress deny; the dnsmasq on
#   the bridge gateway is not reachable from eth0
# (a) and (b) start the built image with the PID-1 command the devcontainer
# CLI used for the first container, so the entrypoint runs as in a real start.
# All cases run; failures are reported at the end.
set -uo pipefail

image="${1:-debian:trixie}"
feature="$(cd "$(dirname "$0")/../../../src/firewall" && pwd)"
# pull_busybox (retries, Docker Hub can be flaky), on the host and, via
# $helpers, in the containers.
# shellcheck source=test/firewall/checks.sh
. "$(dirname "$0")/../checks.sh"
work="$(mktemp -d)"
log="$work.log"
net="firewall-host-test-$$"
dwork="$(mktemp -d)"
dnet="firewall-host-dind-$$"
dind_image="mcr.microsoft.com/devcontainers/base:ubuntu-24.04"
label="firewall-host-test=$$"
failed=()
# The images that were absent before the run, so only the run pulled them.
new_images=()

# track_images <ref...>: remembers the images that are not on the host yet.
track_images() {
    local ref
    for ref in "$@"; do
        docker image inspect "$ref" >/dev/null 2>&1 || new_images+=("$ref")
    done
}

# Removes what the run created: containers, networks, the named volumes of
# its containers, the images the devcontainer CLI built and the images it
# pulled that were absent before. Pre-existing images and volumes stay. The
# pulled images go without -f, so one that another container uses stays too.
# The BuildKit cache stays (it cannot be scoped to one run).
cleanup() {
    local ids vols
    # Two queries: several label filters in one query must all match.
    ids="$(
        docker ps -aq --filter "label=devcontainer.local_folder=$work"
        docker ps -aq --filter "label=devcontainer.local_folder=$dwork"
        docker ps -aq --filter "label=$label"
    )"
    # The volumes docker-in-docker created for its container, read before the
    # containers go. Also set when "devcontainer up" failed.
    vols=""
    if [ -n "$ids" ]; then
        # shellcheck disable=SC2086 # one id per word
        vols="$(docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{end}}{{end}}' $ids 2>/dev/null)"
        # shellcheck disable=SC2086 # one id per word
        docker rm -f $ids >/dev/null
    fi
    docker network rm "$net" >/dev/null 2>&1
    docker network rm "$dnet" >/dev/null 2>&1
    # shellcheck disable=SC2086 # one name per word
    [ -z "$vols" ] || docker volume rm $vols >/dev/null 2>&1
    # The images the devcontainer CLI built for this run (named after the
    # workspace folders).
    ids="$(
        for w in "$work" "$dwork"; do
            docker images -q --filter "reference=vsc-$(basename "$w" | tr '[:upper:]' '[:lower:]')-*"
        done
    )"
    # shellcheck disable=SC2086 # one id per word
    [ -z "$ids" ] || docker rmi -f $ids >/dev/null
    [ "${#new_images[@]}" -eq 0 ] || docker rmi "${new_images[@]}" >/dev/null 2>&1
    rm -rf "$work" "$dwork" "$log"
}
trap cleanup EXIT

ok() { echo "ok   $1"; }
fail() {
    echo "FAIL $1"
    failed+=("$1")
}

# expect <label> <command...>: runs the command on the host.
expect() {
    local label="$1"
    shift
    if "$@"; then ok "$label"; else fail "$label"; fi
}

# Helpers for the container scripts: tcp <host> <port> connects within 5 s;
# udp_dns <server> sends a DNS query (example.org, A) to UDP port 53 and
# succeeds if any reply arrives within 3 s; udp_rcode <server> sends a query
# for example.com (A) and prints the response code (0 NOERROR, 3 NXDOMAIN).
# shellcheck disable=SC2016 # expanded in the container
helpers='
tcp() { timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }
udp_dns() {
    timeout 5 bash -c '"'"'
        exec 3<>"/dev/udp/$1/53" || exit 1
        printf "\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03org\x00\x00\x01\x00\x01" >&3
        IFS= read -r -t 3 -N 1 -d "" _ <&3
    '"'"' _ "$1" 2>/dev/null
}
udp_rcode() {
    timeout 5 bash -c '"'"'
        exec 3<>"/dev/udp/$1/53" || exit 1
        printf "\x12\x35\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01" >&3
        set -- $(timeout 3 dd bs=512 count=1 <&3 2>/dev/null | od -An -tu1 -N4)
        [ "$#" -eq 4 ] && echo $(($4 & 15))
    '"'"' _ "$1" 2>/dev/null
}
'
helpers+="$(declare -f pull_busybox)"

# inside_as <user> <container> <label> <script>: runs a bash script with the
# helpers in the container as <user>.
inside_as() {
    local u="$1" c="$2" label="$3"
    if docker exec -u "$u" "$c" bash -c "$helpers
$4"; then ok "$label"; else fail "$label"; fi
}

# inside <container> <label> <script>: inside_as root.
inside() { inside_as 0 "$@"; }

echo "== firewall host tests on $image"

# Before the first "devcontainer up", which pulls the images.
track_images "$image" "$dind_image" busybox
docker network create "$net" >/dev/null || exit 1
mkdir -p "$work/.devcontainer"
cp -r "$feature" "$work/.devcontainer/firewall"
jq -n --arg image "$image" --arg net "$net" '
    {
        image: $image,
        runArgs: ["--network=\($net)"],
        features: {
            "./firewall": { egressPolicy: "deny", egressAllow: "npmjs.org" }
        },
        postStartCommand: "date +%s%N >> /tmp/user-post-start"
    }' >"$work/.devcontainer/devcontainer.json"

if ! devcontainer up --workspace-folder "$work" >"$log" 2>&1; then
    cat "$log"
    echo "FAIL devcontainer up"
    exit 1
fi
c="$(docker ps -q --filter "label=devcontainer.local_folder=$work")"

healthy() {
    inside "$c" "$1: ready marker of this start" 'FW_READY_TIMEOUT=0 /usr/local/share/firewall/wait-ready.sh'
    inside "$c" "$1: upstream is Docker's embedded DNS" 'grep -qx "nameserver 127.0.0.11" /usr/local/share/firewall/upstream-resolv.conf'
    inside "$c" "$1: resolv.conf points to dnsmasq" '[ "$(grep ^nameserver /etc/resolv.conf)" = "nameserver 127.0.0.1" ]'
    inside "$c" "$1: allowed domain resolves through dnsmasq and 127.0.0.11" 'getent hosts registry.npmjs.org >/dev/null'
    inside "$c" "$1: TCP 443 to registry.npmjs.org" 'tcp registry.npmjs.org 443'
    inside "$c" "$1: example.com NXDOMAIN" 'rc=0; getent hosts example.com || rc=$?; [ "$rc" -eq 2 ]'
    inside "$c" "$1: no TCP to 1.1.1.1:443" '! tcp 1.1.1.1 443'
    # Only dnsmasq may query Docker's embedded DNS (it forwards out).
    inside_as dnsmasq "$c" "$1: dnsmasq user reaches 127.0.0.11 (probe works)" 'udp_dns 127.0.0.11'
    # Root (e.g. dockerd of docker-in-docker forwarding for nested containers
    # started before the firewall) asking dnsmasq's upstream gets dnsmasq.
    inside_as dnsmasq "$c" "$1: dnsmasq user gets the real 127.0.0.11 (example.com NOERROR)" '[ "$(udp_rcode 127.0.0.11)" = 0 ]'
    inside "$c" "$1: root asking 127.0.0.11 gets dnsmasq (example.com NXDOMAIN)" '[ "$(udp_rcode 127.0.0.11)" = 3 ]'
    inside_as 65534 "$c" "$1: non-root: no UDP DNS to 127.0.0.11" '! udp_dns 127.0.0.11'
    inside_as 65534 "$c" "$1: non-root: no TCP to 127.0.0.11:53" '! tcp 127.0.0.11 53'
    inside_as 65534 "$c" "$1: non-root: DNS to dnsmasq works" 'udp_dns 127.0.0.1'
}

healthy "start"
inside "$c" "start: user postStartCommand ran once" '[ "$(wc -l </tmp/user-post-start)" -eq 1 ]'
inside "$c" "start: keep the marker of this start" 'cp /run/firewall.ready /root/old-marker'

# Restart through the CLI: Docker rewrites resolv.conf on every start, the
# entrypoint (re-reading the upstreams) and the start gate run again.
docker stop "$c" >/dev/null
if devcontainer up --workspace-folder "$work" >"$log" 2>&1; then
    ok "restart: devcontainer up"
else
    cat "$log"
    fail "restart: devcontainer up"
fi
healthy "restart"
inside "$c" "restart: user postStartCommand ran again" '[ "$(wc -l </tmp/user-post-start)" -eq 2 ]'
expect "restart: entrypoint logged ready twice" \
    bash -c "[ \"\$(docker logs $c 2>&1 | grep -c '^firewall: ready')\" -eq 2 ]"
expect "restart: both starts read the upstreams from /etc/resolv.conf" \
    bash -c "[ \"\$(docker logs $c 2>&1 | grep -c '^firewall: upstream nameservers from /etc/resolv.conf\$')\" -eq 2 ]"
inside "$c" "restart: the marker of the earlier start is not accepted" \
    '! FW_READY_TIMEOUT=1 /usr/local/share/firewall/wait-ready.sh /root/old-marker 2>/dev/null'

# Second run in place: resolv.conf already points to dnsmasq, the saved
# upstreams are used and dnsmasq is restarted.
inside "$c" "in place: entrypoint runs again" '/usr/local/share/firewall/entrypoint.sh >/tmp/rerun.log 2>&1; cat /tmp/rerun.log; grep -q "^firewall: ready" /tmp/rerun.log'
inside "$c" "in place: logged the use of the saved upstreams" 'grep -q "^firewall: /etc/resolv.conf already points to dnsmasq .*: using the upstream nameservers saved in " /tmp/rerun.log'
healthy "in place"

# Network switch: Docker writes a new resolv.conf when a stopped container
# starts on other networks, so the upstreams follow the network. Default
# bridge: no embedded DNS (127.0.0.11), the host's resolvers instead. Then
# back to the user-defined network, so the later cases run unchanged.
docker stop "$c" >/dev/null
expect "network switch: user network -> default bridge, start" \
    bash -c "docker network disconnect $net $c && docker network connect bridge $c && docker start $c >/dev/null"
inside "$c" "network switch: ready on the default bridge" '/usr/local/share/firewall/wait-ready.sh'
inside "$c" "network switch: saved upstreams are the new ones (no 127.0.0.11)" \
    'grep -q "^nameserver " /usr/local/share/firewall/upstream-resolv.conf && ! grep -qx "nameserver 127.0.0.11" /usr/local/share/firewall/upstream-resolv.conf'
inside "$c" "network switch: dns_upstream4 has no 127.0.0.11" \
    's="$(nft list set inet firewall dns_upstream4)" && ! grep -q 127.0.0.11 <<<"$s"'
inside "$c" "network switch: allowed domain resolves" 'getent hosts registry.npmjs.org >/dev/null'
inside "$c" "network switch: example.com NXDOMAIN" 'rc=0; getent hosts example.com || rc=$?; [ "$rc" -eq 2 ]'
expect "network switch: the start read the upstreams from /etc/resolv.conf" \
    bash -c "[ \"\$(docker logs $c 2>&1 | grep -c '^firewall: upstream nameservers from /etc/resolv.conf\$')\" -eq 3 ]"
docker stop "$c" >/dev/null
expect "network switch: default bridge -> user network, start" \
    bash -c "docker network disconnect bridge $c && docker network connect $net $c && docker start $c >/dev/null"
inside "$c" "back on the user network: ready" '/usr/local/share/firewall/wait-ready.sh'
healthy "back on the user network"

# dnsmasq dies (killed as root: the remote user cannot signal it): DNS fails
# closed and nothing reaches 127.0.0.11. A second run of the entrypoint
# recovers.
inside "$c" "dnsmasq died: kill dnsmasq" '
    pid="$(cat /run/firewall-dnsmasq.pid)"
    [ "$(cat "/proc/$pid/comm")" = dnsmasq ] && kill -9 "$pid" || exit 1
    # Gone, or a zombie that PID 1 has not reaped yet.
    for _ in $(seq 50); do
        state="$(sed -n "s/^State:[[:space:]]*\(.\).*/\1/p" "/proc/$pid/status" 2>/dev/null)"
        { [ -z "$state" ] || [ "$state" = Z ]; } && exit 0
        sleep 0.1
    done
    exit 1'
inside "$c" "dnsmasq died: lookups fail" '! getent hosts registry.npmjs.org'
inside_as 65534 "$c" "dnsmasq died: non-root: no DNS to 127.0.0.1" '! udp_dns 127.0.0.1'
inside_as 65534 "$c" "dnsmasq died: non-root: no UDP DNS to 127.0.0.11" '! udp_dns 127.0.0.11'
inside_as 65534 "$c" "dnsmasq died: non-root: no TCP to 127.0.0.11:53" '! tcp 127.0.0.11 53'
inside_as 65534 "$c" "dnsmasq died: non-root: no TCP to 1.1.1.1:443" '! tcp 1.1.1.1 443'
# Root's query to 127.0.0.11 is redirected to the dead dnsmasq: no answer.
inside "$c" "dnsmasq died: root: no UDP DNS to 127.0.0.11" '! udp_dns 127.0.0.11'
inside "$c" "dnsmasq died: ruleset and ready marker stay" \
    'FW_READY_TIMEOUT=0 /usr/local/share/firewall/wait-ready.sh && nft list chain inet firewall egress_rules >/dev/null'
inside "$c" "dnsmasq died: entrypoint runs again" '/usr/local/share/firewall/entrypoint.sh >/tmp/recover.log 2>&1; cat /tmp/recover.log; grep -q "^firewall: ready" /tmp/recover.log'
healthy "after dnsmasq died"

# The PID-1 command of the CLI, to start the image with other options.
built="$(docker inspect -f '{{.Config.Image}}' "$c")"
entry="$(docker inspect -f '{{.Path}}' "$c")"
mapfile -d '' -t args < <(docker inspect "$c" | jq -j '.[0].Args[] + "\u0000"')
run() { docker run -d --label "$label" --entrypoint "$entry" "$@" "$built" "${args[@]}"; }

# lockdown <container> <case>: the lock-down ruleset is loaded, not the
# normal one, and nothing gets out, not even DNS through 127.0.0.11.
lockdown() {
    inside "$1" "$2: lock-down ruleset active" \
        '[ "$(nft list table inet firewall | grep -c "policy drop;")" -eq 3 ] && ! nft list chain inet firewall egress_rules >/dev/null 2>&1'
    inside "$1" "$2: no ready marker" 'test ! -e /run/firewall.ready'
    inside "$1" "$2: no outbound TCP" '! tcp 1.1.1.1 443 && ! tcp 1.0.0.1 443'
    inside "$1" "$2: root: no UDP DNS to 127.0.0.11" '! udp_dns 127.0.0.11'
    inside_as dnsmasq "$1" "$2: dnsmasq user: no UDP DNS to 127.0.0.11" '! udp_dns 127.0.0.11'
    inside_as 65534 "$1" "$2: non-root: no TCP to 127.0.0.11:53" '! tcp 127.0.0.11 53'
}

# (c) A failure in a running container (no upstream left): the entrypoint
# stops the running dnsmasq and loads the lock-down.
inside "$c" "failure in place: entrypoint fails closed" '
    mv /usr/local/share/firewall/upstream-resolv.conf /root/
    /usr/local/share/firewall/entrypoint.sh >/tmp/fail.log 2>&1
    cat /tmp/fail.log
    grep -q "^(!) firewall: lock-down ruleset loaded" /tmp/fail.log'
inside "$c" "failure in place: dnsmasq stopped" \
    'for p in /proc/[0-9]*; do [ "$(cat "$p/comm" 2>/dev/null)" != dnsmasq ] || exit 1; done'
lockdown "$c" "failure in place"

# (a) Without NET_ADMIN neither the ruleset nor the lock-down loads: the
# entrypoint stops the container.
a="$(run)"
stopped=false
for _ in $(seq 15); do
    if [ "$(docker inspect -f '{{.State.Running}}' "$a")" = false ]; then
        stopped=true
        break
    fi
    sleep 1
done
if [ "$stopped" = true ]; then ok "no NET_ADMIN: container stopped within 15 s"; else fail "no NET_ADMIN: container stopped within 15 s"; fi
docker logs "$a" 2>&1 | sed 's/^/    log: /'
expect "no NET_ADMIN: logged the failure" bash -c "docker logs $a 2>&1 | grep -q '^(!) firewall: cannot load the lock-down ruleset either, stopping the container'"

# (b) dnsmasq cannot start: lock-down, the container keeps running, not ready.
# On the user-defined network, so 127.0.0.11 exists.
b="$(run --network "$net" --cap-add NET_ADMIN -v /dev/null:/usr/sbin/dnsmasq)"
for _ in $(seq 15); do
    docker logs "$b" 2>&1 | grep -q 'lock-down ruleset loaded' && break
    sleep 1
done
docker logs "$b" 2>&1 | sed 's/^/    log: /'
expect "broken dnsmasq: logged the failure" bash -c "docker logs $b 2>&1 | grep -q '^(!) firewall: cannot start dnsmasq'"
expect "broken dnsmasq: lock-down loaded" bash -c "docker logs $b 2>&1 | grep -q '^(!) firewall: lock-down ruleset loaded'"
sleep 2
expect "broken dnsmasq: container keeps running" \
    bash -c "[ \"\$(docker inspect -f '{{.State.Running}}' $b)\" = true ]"
lockdown "$b" "broken dnsmasq"
# A marker that is not of this start (e.g. left in /run) does not open the gate.
inside "$b" "broken dnsmasq: wait-ready.sh fails after 30 s, even with a stale marker" \
    'echo 1 >/run/firewall.ready; ! /usr/local/share/firewall/wait-ready.sh'

# (d) docker-in-docker: the dev container (10.231.231.2) runs a nested httpd
# published on 18080. Sibling containers connect to that port; Docker's DNAT
# in the dev container forwards them to the nested container (forward chain,
# eth0 -> docker0). Only the ingress-allowed sibling (.10) gets in, in egress
# allow and egress deny. ingressAllow needs a fixed subnet.
echo "== docker-in-docker: inbound to nested containers"
sub=10.231.231
mkdir -p "$dwork/.devcontainer"
cp -r "$feature" "$dwork/.devcontainer/firewall"
jq -n --arg image "$dind_image" --arg net "$dnet" --arg sub "$sub" '
    {
        image: $image,
        runArgs: ["--network=\($net)", "--ip=\($sub).2"],
        features: {
            "ghcr.io/devcontainers/features/docker-in-docker:4": {},
            "./firewall": { ingressPolicy: "deny", ingressAllow: "\($sub).10" }
        }
    }' >"$dwork/.devcontainer/devcontainer.json"
d=""
if docker network create --subnet "$sub.0/24" "$dnet" >/dev/null &&
    pull_busybox &&
    devcontainer up --workspace-folder "$dwork" >"$log" 2>&1; then
    d="$(docker ps -q --filter "label=devcontainer.local_folder=$dwork")"
    ok "dind: devcontainer up"
else
    cat "$log"
    fail "dind: devcontainer up"
fi

# from <last octet> <command...>: runs a busybox command in a sibling
# container with the address $sub.<last octet>.
from() {
    local ip="$sub.$1"
    shift
    # Not $label: expect() has a local of that name.
    timeout 60 docker run --rm --label "firewall-host-test=$$" --network "$dnet" --ip "$ip" "$@"
}
# web <last octet>: the sibling fetches the nested httpd's published port.
web() { from "$1" busybox wget -q -T 5 -O /dev/null "http://$sub.2:18080/hostname"; }
no_web() { ! web "$1"; }

# phase <name>: the allowed sibling gets in, the other one does not.
phase() {
    expect "dind $1: ingress-allowed sibling reaches the nested published port" web 10
    expect "dind $1: other sibling does not" no_web 11
}

if [ -n "$d" ]; then
    inside "$d" "dind: nested httpd published on 18080" '
        for _ in $(seq 60); do docker info >/dev/null 2>&1 && break; sleep 1; done
        pull_busybox &&
            docker run -d --name web -p 18080:8080 busybox httpd -f -p 8080 -h /etc >/dev/null &&
            sleep 1 && curl -sf -o /dev/null --max-time 5 http://127.0.0.1:18080/hostname'
    phase "egress allow"
    # Same container in egress deny: re-render the ruleset as the build would.
    inside "$d" "dind: egress deny in place" '
        cd /usr/local/share/firewall &&
            sed -i "s/^FW_EGRESS_POLICY=.*/FW_EGRESS_POLICY=deny/" feature.env &&
            . ./lib.sh && . ./feature.env && fw_render_nft >firewall.nft &&
            ./entrypoint.sh >/root/deny.log 2>&1
        cat /root/deny.log
        grep -q "^firewall: ready (egress deny, ingress deny" /root/deny.log'
    phase "egress deny"
    # Strict host: the bridge gateway (dnsmasq listens there) routed via eth0.
    gw0="$(docker exec "$d" docker network inspect -f '{{(index .IPAM.Config 0).Gateway}}' bridge)"
    via() { from 10 --cap-add NET_ADMIN busybox sh -c "ip route add $gw0 via $sub.2 && $1"; }
    expect "dind: control: published port via the routed bridge gateway" \
        via "wget -q -T 5 -O /dev/null http://$gw0:18080/hostname"
    # Any answer (also NXDOMAIN) means dnsmasq was reached. A guard, not proof
    # of the nft rule alone: locally the query got no answer without the rule
    # either (dnsmasq or Docker drops it too).
    dns_answer() { via "timeout 10 nslookup example.com $gw0 2>&1 | grep -qE 'NXDOMAIN|^Name:'"; }
    no_dns_answer() { ! dns_answer; }
    expect "dind: no DNS to dnsmasq on the bridge gateway from eth0" no_dns_answer
fi

if [ "${#failed[@]}" -gt 0 ]; then
    printf 'Failed: %s\n' "${failed[@]}"
    exit 1
fi
echo "All firewall host tests passed"
