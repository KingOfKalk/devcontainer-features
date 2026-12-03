#!/usr/bin/env bash
# egressDeny: example.com (policy allow): the domain and its subdomains get
# NXDOMAIN, everything else works. Runs as the remote user vscode.
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib
# shellcheck source=test/firewall/checks.sh
source ./checks.sh

check "running as the remote user" bash -c '[ "$(id -un)" = vscode ]'
check "firewall up" firewall_up
check "dnsmasq running as dnsmasq" dnsmasq_running
check "example.com: NXDOMAIN" nxdomain example.com
check "www.example.com: NXDOMAIN" nxdomain www.example.com
check "github.com resolves" resolves github.com
check "TCP 443 to github.com" tcp github.com 443
check "HTTPS to github.com" curl -sS -o /dev/null --max-time 20 https://github.com
check "sudo -n is refused" bash -c '! sudo -n true'

reportResults
