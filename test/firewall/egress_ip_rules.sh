#!/usr/bin/env bash
# IPv4 and IPv6 IPs and CIDRs in all four lists, asserted in the live ruleset
# (Docker's default network has no IPv6), plus a live IPv4 deny.
#   egressDeny   1.1.1.1, 192.0.2.0/24, 2001:db8::/32
#   egressAllow  192.0.2.7, 2001:db8:1::/48
#   ingressDeny  198.51.100.0/24, 2001:db8:dead::/48
#   ingressAllow 198.51.100.7, 2001:db8:dead::7
# Plain image, remote user root (reads the live ruleset).
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib
# shellcheck source=test/firewall/checks.sh
source ./checks.sh

check "running as root" bash -c '[ "$(id -u)" = 0 ]'
check "firewall up" firewall_up
check "egress: IPv4 deny" chain_has egress_rules "ip daddr 1.1.1.1 drop"
check "egress: IPv4 allow inside a denied CIDR" \
    chain_order egress_rules "ip daddr 192.0.2.7 accept" "ip daddr 192.0.2.0/24 drop"
check "egress: IPv6 allow inside a denied CIDR" \
    chain_order egress_rules "ip6 daddr 2001:db8:1::/48 accept" "ip6 daddr 2001:db8::/32 drop"
check "egress: static rules before the domain sets" \
    chain_order egress_rules "ip6 daddr 2001:db8::/32 drop" "ip daddr @egress_allow4 accept"
check "ingress: IPv4 allow inside a denied CIDR" \
    chain_order ingress_rules "ip saddr 198.51.100.7 accept" "ip saddr 198.51.100.0/24 drop"
check "ingress: IPv6 allow inside a denied CIDR" \
    chain_order ingress_rules "ip6 saddr 2001:db8:dead::7 accept" "ip6 saddr 2001:db8:dead::/48 drop"
check "output and forward use the egress rules" \
    bash -c 'nft list chain inet firewall output | grep -q "jump egress_rules" && nft list chain inet firewall forward | grep -q "jump egress_rules"'
check "no TCP to the denied 1.1.1.1:443" no_tcp 1.1.1.1 443
check "TCP 443 to 1.0.0.1 (policy allow)" tcp 1.0.0.1 443

reportResults
