#!/usr/bin/env bash
# The most specific entry wins (policy allow):
#   egressDeny  example.com, iana.org, 1.0.0.0/24, 1.1.1.1
#   egressAllow www.example.com, iana.org, 1.0.0.1, 1.1.1.1
# www.example.com is an exception inside the denied example.com; iana.org and
# 1.1.1.1 are on both lists, so they are denied; 1.0.0.1 is allowed inside
# the denied CIDR.
# Plain image, remote user root (reads the live ruleset).
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib
# shellcheck source=test/firewall/checks.sh
source ./checks.sh

check "running as root" bash -c '[ "$(id -u)" = 0 ]'
check "firewall up" firewall_up
check "www.example.com resolves" resolves www.example.com
check "TCP 443 to www.example.com" tcp www.example.com 443
check "example.com: NXDOMAIN" nxdomain example.com
check "iana.org on both lists: NXDOMAIN" nxdomain iana.org
check "www.iana.org: NXDOMAIN" nxdomain www.iana.org
check "1.0.0.1 accepted before 1.0.0.0/24 dropped" \
    chain_order egress_rules "ip daddr 1.0.0.1 accept" "ip daddr 1.0.0.0/24 drop"
check "TCP 443 to 1.0.0.1 (allowed inside the denied CIDR)" tcp 1.0.0.1 443
check "1.1.1.1 on both lists: dropped before accepted" \
    chain_order egress_rules "ip daddr 1.1.1.1 drop" "ip daddr 1.1.1.1 accept"
check "no TCP to 1.1.1.1:443 (on both lists)" no_tcp 1.1.1.1 443

reportResults
