#!/usr/bin/env bash
# egressDeny: example.com (policy allow): the domain and its subdomains get
# NXDOMAIN, everything else works; other resolvers (TCP/UDP 53, TCP 853)
# are blocked although the policy allows. Runs as the remote user vscode.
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
# Policy allow: only the DNS rules stop other resolvers (no policy drop).
check "DNS to dnsmasq over UDP (probe works)" udp_dns 127.0.0.1
check "no TCP to another resolver (1.1.1.1:53)" no_tcp 1.1.1.1 53
check "no DNS over TLS (1.1.1.1:853)" no_tcp 1.1.1.1 853
check "no TCP to 8.8.8.8:53" no_tcp 8.8.8.8 53
check "no UDP DNS to 1.1.1.1" no_udp_dns 1.1.1.1
check "no UDP DNS to 8.8.8.8" no_udp_dns 8.8.8.8
check "sudo -n is refused" bash -c '! sudo -n true'

reportResults
