#!/usr/bin/env bash
# egressPolicy deny, egressAllow npmjs.org: only npmjs.org (and subdomains)
# resolves and connects; other names get NXDOMAIN, IPs and other resolvers
# are blocked. Runs as the remote user vscode (no DNS exemption for root).
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib
# shellcheck source=test/firewall/checks.sh
source ./checks.sh

check "running as the remote user" bash -c '[ "$(id -un)" = vscode ]'
check "firewall up" firewall_up
check "dnsmasq running as dnsmasq" dnsmasq_running
# Resolved by dnsmasq through the original upstream; the answer fills the
# egress_allow sets.
check "registry.npmjs.org resolves" resolves registry.npmjs.org
check "TCP 443 to registry.npmjs.org" tcp registry.npmjs.org 443
check "HTTPS to registry.npmjs.org" curl -sS -o /dev/null --max-time 20 https://registry.npmjs.org/
check "example.com: NXDOMAIN" nxdomain example.com
check "github.com: NXDOMAIN" nxdomain github.com
check "no TCP to 1.1.1.1:443" no_tcp 1.1.1.1 443
check "no TCP to another resolver (1.1.1.1:53)" no_tcp 1.1.1.1 53
check "no DNS over TLS (1.1.1.1:853)" no_tcp 1.1.1.1 853
check "no TCP to 8.8.8.8:53" no_tcp 8.8.8.8 53
check "no UDP DNS to 1.1.1.1" no_udp_dns 1.1.1.1

reportResults
