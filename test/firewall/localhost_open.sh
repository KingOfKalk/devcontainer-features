#!/usr/bin/env bash
# egressPolicy deny, ingressPolicy deny, empty lists: loopback stays open, a
# server on 127.0.0.1 and on ::1 is reachable via localhost, while outside
# traffic is blocked. Runs as the remote user vscode.
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib
# shellcheck source=test/firewall/checks.sh
source ./checks.sh

# serve <4|6> <address> <port>: a background TCP server that answers "hello".
PIDS=()
serve() {
    perl -MSocket=:all -e '
        my ($fam, $addr, $port) = @ARGV;
        my $af = $fam eq "6" ? AF_INET6 : AF_INET;
        socket(my $s, $af, SOCK_STREAM, 0) or die "socket: $!";
        setsockopt($s, SOL_SOCKET, SO_REUSEADDR, 1);
        my $sa = $fam eq "6" ? pack_sockaddr_in6($port, inet_pton(AF_INET6, $addr))
                             : pack_sockaddr_in($port, inet_aton($addr));
        bind($s, $sa) or die "bind: $!";
        listen($s, 5) or die "listen: $!";
        while (accept(my $c, $s)) { print $c "hello\n"; close $c }
    ' "$@" &
    PIDS+=("$!")
}

# hello <host> <port>: connects and reads "hello".
hello() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2" && read -r l <&3 && [ "$l" = hello ]' _ "$1" "$2"; }

serve 4 127.0.0.1 18080
serve 6 ::1 18081
sleep 1

check "running as the remote user" bash -c '[ "$(id -un)" = vscode ]'
check "firewall up" firewall_up
check "localhost resolves via /etc/hosts" bash -c 'getent hosts localhost | grep -q "127.0.0.1\|::1"'
check "server on 127.0.0.1 via localhost" hello localhost 18080
check "server on 127.0.0.1" hello 127.0.0.1 18080
check "server on ::1 via localhost" hello localhost 18081
check "server on ::1" hello ::1 18081
check "outside blocked: no TCP to 1.1.1.1:443" no_tcp 1.1.1.1 443
check "outside blocked: example.com NXDOMAIN" nxdomain example.com

kill "${PIDS[@]}" 2>/dev/null || true
reportResults
