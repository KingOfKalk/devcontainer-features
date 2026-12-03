#!/usr/bin/env bash
# Host-side tests of the firewall feature, run by the CI job "host" once per
# architecture (needs Docker and the devcontainer CLI). They cover what
# "devcontainer features test" cannot express:
# - start on a user-defined network (Docker's embedded DNS 127.0.0.11 as
#   upstream) in policy deny, the start gate, a restart and a second run of
#   the entrypoint in place (resolv.conf already points to dnsmasq)
# - fail closed: (a) without NET_ADMIN the container stops within 15 s;
#   (b) with a broken dnsmasq it keeps running in lock-down (no outbound
#   TCP, no ready marker, wait-ready.sh fails)
# (a) and (b) start the built image with the PID-1 command the devcontainer
# CLI used for the first container, so the entrypoint runs as in a real start.
# All cases run; failures are reported at the end.
set -uo pipefail

image="${1:-debian:trixie}"
feature="$(cd "$(dirname "$0")/../../../src/firewall" && pwd)"
work="$(mktemp -d)"
log="$work.log"
net="firewall-host-test-$$"
label="firewall-host-test=$$"
failed=()

cleanup() {
    local ids
    # Two queries: several label filters in one query must all match.
    ids="$(
        docker ps -aq --filter "label=devcontainer.local_folder=$work"
        docker ps -aq --filter "label=$label"
    )"
    # shellcheck disable=SC2086 # one id per word
    [ -z "$ids" ] || docker rm -f $ids >/dev/null
    docker network rm "$net" >/dev/null 2>&1
    rm -rf "$work" "$log"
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

# inside <container> <label> <script>: runs a bash script in the container as root.
inside() {
    local c="$1" label="$2"
    if docker exec -u 0 "$c" bash -c "$3"; then ok "$label"; else fail "$label"; fi
}

tcp='tcp() { timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; };'

echo "== firewall host tests on $image"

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
    inside "$c" "$1: ready marker" 'test -e /run/firewall.ready'
    inside "$c" "$1: upstream is Docker's embedded DNS" 'grep -qx "nameserver 127.0.0.11" /usr/local/share/firewall/upstream-resolv.conf'
    inside "$c" "$1: resolv.conf points to dnsmasq" '[ "$(grep ^nameserver /etc/resolv.conf)" = "nameserver 127.0.0.1" ]'
    inside "$c" "$1: allowed domain resolves through dnsmasq and 127.0.0.11" 'getent hosts registry.npmjs.org >/dev/null'
    inside "$c" "$1: TCP 443 to registry.npmjs.org" "$tcp"' tcp registry.npmjs.org 443'
    inside "$c" "$1: example.com NXDOMAIN" 'rc=0; getent hosts example.com || rc=$?; [ "$rc" -eq 2 ]'
    inside "$c" "$1: no TCP to 1.1.1.1:443" "$tcp"' ! tcp 1.1.1.1 443'
}

healthy "start"
inside "$c" "start: user postStartCommand ran once" '[ "$(wc -l </tmp/user-post-start)" -eq 1 ]'

# Restart through the CLI: Docker may rewrite resolv.conf, the entrypoint and
# the start gate run again.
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

# Second run in place: resolv.conf already points to dnsmasq, the saved
# upstreams are used and dnsmasq is restarted.
inside "$c" "in place: entrypoint runs again" '/usr/local/share/firewall/entrypoint.sh >/tmp/rerun.log 2>&1; cat /tmp/rerun.log; grep -q "^firewall: ready" /tmp/rerun.log'
healthy "in place"

# The PID-1 command of the CLI, to start the image with other options.
built="$(docker inspect -f '{{.Config.Image}}' "$c")"
entry="$(docker inspect -f '{{.Path}}' "$c")"
mapfile -d '' -t args < <(docker inspect "$c" | jq -j '.[0].Args[] + "\u0000"')
run() { docker run -d --label "$label" --entrypoint "$entry" "$@" "$built" "${args[@]}"; }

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
b="$(run --cap-add NET_ADMIN -v /dev/null:/usr/sbin/dnsmasq)"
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
inside "$b" "broken dnsmasq: lock-down ruleset active" '[ "$(nft list table inet firewall | grep -c "policy drop;")" -eq 3 ]'
inside "$b" "broken dnsmasq: no ready marker" 'test ! -e /run/firewall.ready'
inside "$b" "broken dnsmasq: no outbound TCP" "$tcp"' ! tcp 1.1.1.1 443 && ! tcp 1.0.0.1 443'
inside "$b" "broken dnsmasq: wait-ready.sh fails after 30 s" '! /usr/local/share/firewall/wait-ready.sh'

if [ "${#failed[@]}" -gt 0 ]; then
    printf 'Failed: %s\n' "${failed[@]}"
    exit 1
fi
echo "All firewall host tests passed"
