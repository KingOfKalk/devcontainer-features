#!/usr/bin/env bash
# docker-in-docker + egressDeny example.com: nested containers resolve
# through dnsmasq, on the default bridge and on a user-defined network,
# whichever resolver they ask. The forward chain (nested traffic) and the
# nested DNS redirect are asserted in the loaded ruleset; deny-mode traffic
# is checked live in with_dind_deny. Runs as the remote user vscode (in the
# docker group, so the entrypoint warns; expected).
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib
# shellcheck source=test/firewall/checks.sh
source ./checks.sh

net=firewall-test-net

# redirects_two: both bridge kinds have the DNS redirect.
redirects_two() { [ "$(rendered_chain nested_dns | grep -c " th dport 53 redirect")" = 2 ]; }
# input_bridges_dns_only: the bridge rules in input accept DNS only.
input_bridges_dns_only() {
    [ "$(rendered_chain input | grep -c iifname)" = 2 ] &&
        [ "$(rendered_chain input | grep iifname | grep -c "th dport 53 accept")" = 2 ]
}
SERVE_PID=""
cleanup() {
    docker network rm "$net" >/dev/null 2>&1 || true
    [ -z "$SERVE_PID" ] || kill "$SERVE_PID" 2>/dev/null || true
}
trap cleanup EXIT

check "running as the remote user" bash -c '[ "$(id -un)" = vscode ]'
check "firewall up" firewall_up
check "dockerd up" dockerd_up
check "pull busybox" pull_busybox
check "create a user-defined network" docker network create "$net"

# Default bridge: dockerd gives nested containers public resolvers (resolv.conf
# of this container points to loopback); they are redirected to dnsmasq.
check "default bridge: github.com resolves" nested_resolves bridge github.com
check "default bridge: example.com NXDOMAIN" nested_nxdomain bridge example.com
check "default bridge: www.example.com NXDOMAIN" nested_nxdomain bridge www.example.com
check "default bridge: another resolver (1.1.1.1) is redirected to dnsmasq" \
    nested_nxdomain bridge example.com 1.1.1.1
check "default bridge: TCP 443 to github.com" nested_tcp bridge github.com 443
check "default bridge: no DNS over TLS (1.1.1.1:853)" no_nested_tcp bridge 1.1.1.1 853
# Ingress allow: a nested container reaches a server of this container on
# its bridge address (with_dind_deny checks the same path is blocked).
serve_hello 18090
sleep 1
check "ingress allow: nested container reaches a server of this container" nested_tcp bridge "$(bridge_gateway)" 18090
# User-defined network: Docker's embedded DNS in the nested container
# forwards to dnsmasq.
check "user-defined network: github.com resolves" nested_resolves "$net" github.com
check "user-defined network: example.com NXDOMAIN" nested_nxdomain "$net" example.com
check "user-defined network: another resolver (8.8.8.8) is redirected to dnsmasq" \
    nested_nxdomain "$net" example.com 8.8.8.8

# The loaded ruleset (deny-mode forwarding: the same chain with policy drop).
check "forward: nested traffic passes the egress rules" rendered_has forward "jump egress_rules"
check "forward: other resolvers dropped for nested containers" \
    rendered_order forward "th dport { 53, 853 } drop" "jump egress_rules"
check "forward: within the default bridge" \
    rendered_order forward 'iifname "docker0" oifname "docker0" accept' "th dport { 53, 853 } drop"
check "forward: within user-defined networks" \
    rendered_order forward 'iifname "br-*" oifname "br-*" accept' "th dport { 53, 853 } drop"
check "forward: connections into the default bridge use the ingress rules" \
    rendered_order forward 'oifname "docker0" jump ingress_rules' "th dport { 53, 853 } drop"
check "forward: connections into user-defined networks use the ingress rules" \
    rendered_order forward 'oifname "br-*" jump ingress_rules' "th dport { 53, 853 } drop"
check "nested_dns: DNS from the bridges redirected to dnsmasq" redirects_two
check "input: only DNS from the bridges" input_bridges_dns_only

reportResults
