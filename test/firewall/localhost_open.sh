#!/usr/bin/env bash
# egressPolicy deny, ingressPolicy deny, empty lists: loopback stays open, a
# server on 127.0.0.1 and on ::1 is reachable via localhost, while outside
# traffic is blocked. Runs as the remote user vscode.
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib
# shellcheck source=test/firewall/checks.sh
source ./checks.sh

PIDS=()
serve_hello 18080 127.0.0.1
PIDS+=("$SERVE_PID")
serve_hello 18081 ::1
PIDS+=("$SERVE_PID")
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
