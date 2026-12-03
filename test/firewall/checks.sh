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

# firewall_up: the entrypoint finished and DNS goes to dnsmasq only.
firewall_up() {
    [ -e /run/firewall.ready ] &&
        [ "$(stat -c %U /run/firewall.ready)" = root ] &&
        [ "$(grep '^nameserver' /etc/resolv.conf)" = 'nameserver 127.0.0.1' ]
}

# dnsmasq_running: the process in the pid file is dnsmasq, not root.
dnsmasq_running() {
    local pid
    pid="$(cat /run/firewall-dnsmasq.pid)" &&
        [ "$(cat "/proc/$pid/comm")" = dnsmasq ] &&
        [ "$(stat -c %U "/proc/$pid")" = dnsmasq ]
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
