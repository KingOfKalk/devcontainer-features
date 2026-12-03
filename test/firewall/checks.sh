# shellcheck shell=bash
# Shared checks, sourced by the scenario scripts after
# dev-container-features-test-lib. Need only bash, getent and timeout, so they
# work on plain images too (no curl, no dig).

# tcp <host> <port>: a TCP connection opens within 5 s.
tcp() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null; }

# no_tcp <host> <port>: no TCP connection within 5 s (dropped or refused).
no_tcp() { ! tcp "$1" "$2"; }

# resolves <name>: the name has an address (through dnsmasq).
resolves() { getent hosts "$1" >/dev/null; }

# nxdomain <name>: the lookup fails with "not found" (getent exit 2), not
# with a timeout or another error.
nxdomain() {
    local rc=0
    timeout 10 getent hosts "$1" >/dev/null || rc=$?
    [ "$rc" -eq 2 ]
}

# firewall_up: the entrypoint finished in this start (marker of the current
# PID 1) and DNS goes to dnsmasq only.
firewall_up() {
    [ -e /run/firewall.ready ] &&
        [ "$(stat -c %U /run/firewall.ready)" = root ] &&
        FW_READY_TIMEOUT=0 /usr/local/share/firewall/wait-ready.sh &&
        [ "$(grep '^nameserver' /etc/resolv.conf)" = 'nameserver 127.0.0.1' ]
}

# dnsmasq_running: the process in the pid file is dnsmasq, not root.
dnsmasq_running() {
    local pid
    pid="$(cat /run/firewall-dnsmasq.pid)" &&
        [ "$(cat "/proc/$pid/comm")" = dnsmasq ] &&
        [ "$(stat -c %U "/proc/$pid")" = dnsmasq ]
}

# dnsmasq_unkillable: the current user cannot signal dnsmasq. The pid file is
# readable and the process is alive, so the failing kill is the permission
# check, not a stale pid.
dnsmasq_unkillable() {
    local pid
    pid="$(cat /run/firewall-dnsmasq.pid)" &&
        [ -d "/proc/$pid" ] &&
        ! kill -0 "$pid" 2>/dev/null
}

# chain_has <chain> <text>: the live chain contains <text> (root only).
chain_has() { nft list chain inet firewall "$1" | grep -qF -- "$2"; }

# chain_order <chain> <first> <second>: both in the live chain, <first> on an
# earlier line (root only).
chain_order() {
    local out a b
    out="$(nft list chain inet firewall "$1")" || return 1
    a="$(printf '%s\n' "$out" | grep -nF -m1 -- "$2" | cut -d: -f1)"
    b="$(printf '%s\n' "$out" | grep -nF -m1 -- "$3" | cut -d: -f1)"
    [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}

# udp_dns <server>: sends a DNS query (example.org, A) over UDP port 53 and
# succeeds if any reply arrives within 3 s. Dropped packets get no reply.
udp_dns() {
    timeout 5 bash -c '
        exec 3<>"/dev/udp/$1/53" || exit 1
        printf "\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03org\x00\x00\x01\x00\x01" >&3
        IFS= read -r -t 3 -N 1 -d "" _ <&3
    ' _ "$1" 2>/dev/null
}

# no_udp_dns <server>: no reply to a UDP DNS query within 3 s.
no_udp_dns() { ! udp_dns "$1"; }

# rendered_chain <chain>: the lines of one chain of the ruleset the entrypoint
# loaded (firewall.nft, readable by everyone; firewall_up proves it loaded),
# for checks as a non-root remote user.
rendered_chain() {
    sed -n "/^[[:space:]]*chain $1 {/,/^[[:space:]]*}/p" /usr/local/share/firewall/firewall.nft
}

# rendered_has <chain> <text>: the chain contains <text>.
rendered_has() { rendered_chain "$1" | grep -qF -- "$2"; }

# rendered_order <chain> <first> <second>: both in the chain, <first> on an
# earlier line.
rendered_order() {
    local out a b
    out="$(rendered_chain "$1")"
    a="$(printf '%s\n' "$out" | grep -nF -m1 -- "$2" | cut -d: -f1)"
    b="$(printf '%s\n' "$out" | grep -nF -m1 -- "$3" | cut -d: -f1)"
    [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}

# --- docker-in-docker (needs docker and the busybox image) ---

# dockerd_up: the dockerd of docker-in-docker answers within 60 s.
dockerd_up() {
    local _
    for _ in $(seq 60); do
        docker info >/dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}

# pull_busybox: pulls busybox (3 tries, Docker Hub can be flaky).
pull_busybox() {
    local _
    for _ in 1 2 3; do
        timeout 120 docker pull -q busybox >/dev/null && return 0
        sleep 5
    done
    return 1
}

# nested <docker run args...>: runs a nested container (60 s at most).
nested() { timeout 60 docker run --rm "$@"; }

# nested_resolves <network> <name> [server]: in a busybox container on
# <network>, nslookup finds an address for <name>.
nested_resolves() {
    local out
    out="$(nested --network "$1" busybox nslookup "$2" ${3:+"$3"} 2>&1)" || return 1
    printf '%s\n' "$out" | grep -q "^Name:[[:space:]]*$2"
}

# nested_nxdomain <network> <name> [server]: nslookup gets NXDOMAIN.
nested_nxdomain() {
    local out
    out="$(nested --network "$1" busybox nslookup "$2" ${3:+"$3"} 2>&1)" && return 1
    printf '%s\n' "$out" | grep -q NXDOMAIN
}

# nested_tcp <network> <host> <port>: a busybox container on <network> opens
# a TCP connection within 5 s.
nested_tcp() {
    nested --network "$1" busybox nc -w 5 "$2" "$3" </dev/null >/dev/null 2>&1
}

# no_nested_tcp <network> <host> <port>: no TCP connection within 5 s.
no_nested_tcp() { ! nested_tcp "$@"; }

# serve_hello <port> [address]: a background TCP server on <address>:<port>
# (default 0.0.0.0; IPv6 if the address has a ":") that answers "hello"; its
# PID goes to SERVE_PID.
serve_hello() {
    perl -MSocket=:all -e '
        my ($port, $addr) = @ARGV;
        my $v6 = $addr =~ /:/;
        socket(my $s, $v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0) or die "socket: $!";
        setsockopt($s, SOL_SOCKET, SO_REUSEADDR, 1);
        my $sa = $v6 ? pack_sockaddr_in6($port, inet_pton(AF_INET6, $addr))
                     : pack_sockaddr_in($port, inet_aton($addr));
        bind($s, $sa) or die "bind: $!";
        listen($s, 5) or die "listen: $!";
        while (accept(my $c, $s)) { print $c "hello\n"; close $c }' "$1" "${2:-0.0.0.0}" &
    # shellcheck disable=SC2034 # read by the scenario scripts
    SERVE_PID=$!
}

# hello <host> <port>: connects from this container and reads "hello".
hello() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2" && read -r l <&3 && [ "$l" = hello ]' _ "$1" "$2"; }

# bridge_gateway: the address of this container on the default bridge.
bridge_gateway() { docker network inspect -f '{{(index .IPAM.Config 0).Gateway}}' bridge; }
