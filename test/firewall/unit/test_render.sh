#!/usr/bin/env bash
# Unit tests for fw_render_nft and fw_render_dnsmasq in src/firewall/lib.sh.
# They check the rendered text only; nft and dnsmasq accept it in the
# real-tool checks of the feature tests.
# shellcheck disable=SC2034 # FW_* variables are read by the sourced lib.sh
set -u
cd "$(dirname "$0")" || exit 1
# shellcheck source=assert.sh
. ./assert.sh
# shellcheck source=../../../src/firewall/lib.sh
. ../../../src/firewall/lib.sh

fw_reset() {
    FW_EGRESS_POLICY=allow
    FW_INGRESS_POLICY=allow
    FW_EGRESS_ALLOW=""
    FW_EGRESS_DENY=""
    FW_INGRESS_ALLOW=""
    FW_INGRESS_DENY=""
    FW_LOCK_SUDO=true
    FW_DNSMASQ_UID=101
}

# line_of <text> <needle>: number of the first line of <text> containing
# <needle>, or 0 if none does.
line_of() {
    local n
    n="$(printf '%s\n' "$1" | grep -n -F -m 1 -- "$2" | cut -d: -f1)"
    echo "${n:-0}"
}

# assert_before <text> <first> <second> <message>: both found, <first> on an
# earlier line than <second>.
assert_before() {
    local a b
    a="$(line_of "$1" "$2")"
    b="$(line_of "$1" "$3")"
    ASSERT_COUNT=$((ASSERT_COUNT + 1))
    if [ "$a" -eq 0 ] || [ "$b" -eq 0 ] || [ "$a" -ge "$b" ]; then
        fail "$4: [$2] (line $a) must come before [$3] (line $b)"
    fi
}

# count_lines <text> <needle>: number of lines containing <needle>.
count_lines() {
    printf '%s\n' "$1" | grep -c -F -- "$2"
}

# chain_of <ruleset> <chain>: the lines of one chain, up to its closing brace.
chain_of() {
    printf '%s\n' "$1" | sed -n "/^[[:space:]]*chain $2 {/,/^[[:space:]]*}/p"
}

sub_nft() ( fw_render_nft )
sub_dnsmasq() ( fw_render_dnsmasq "$@" )
sub_upstream() ( fw_render_upstream_elements "$@" )

# --- fw_render_nft: empty lists, defaults ---
fw_reset
out="$(fw_render_nft)"
assert_eq "table inet firewall" "$(printf '%s\n' "$out" | grep -v -e '^#' -e '^$' | sed -n 1p)" \
    "ruleset starts by creating the table"
assert_eq "delete table inet firewall" "$(printf '%s\n' "$out" | grep -v -e '^#' -e '^$' | sed -n 2p)" \
    "then deletes it, so nft -f is idempotent"
assert_contains "$out" "table inet firewall {" "full table definition follows"
assert_contains "$out" "set egress_allow4 {" "egress_allow4 set declared"
assert_contains "$out" "type ipv4_addr" "egress_allow4 type"
assert_contains "$out" "set egress_allow6 {" "egress_allow6 set declared"
assert_contains "$out" "type ipv6_addr" "egress_allow6 type"
assert_not_contains "$out" "elements" "sets are declared empty"

output="$(chain_of "$out" output)"
input="$(chain_of "$out" input)"
forward="$(chain_of "$out" forward)"
egress="$(chain_of "$out" egress_rules)"
assert_contains "$output" "hook output" "output chain hooks output"
assert_contains "$input" "hook input" "input chain hooks input"
assert_contains "$forward" "hook forward" "forward chain hooks forward"
assert_not_contains "$egress" "hook" "egress_rules is a regular chain"
assert_contains "$output" "policy accept;" "egress allow: output policy accept"
assert_contains "$forward" "policy accept;" "egress allow: forward policy accept"
assert_contains "$input" "policy accept;" "ingress allow: input policy accept"
# Before Docker's DNAT (priority -100), so the DNS rules see the original
# destination (127.0.0.11:53), not the rewritten port.
assert_contains "$output" "hook output priority -110;" "output chain runs before NAT"

# output: always-allowed rules and the DNS lockdown, in order
assert_contains "$output" "ct state established,related accept" "output established"
assert_contains "$output" "icmpv6 type {" "output essential ICMPv6"
assert_contains "$output" "nd-neighbor-solicit" "output neighbor discovery"
assert_contains "$output" "meta l4proto { tcp, udp } th dport 53 meta skuid { 0, 101 } accept" \
    "output upstream queries of dnsmasq and dockerd (root) by uid"
assert_contains "$output" "ip daddr 127.0.0.1 meta l4proto { tcp, udp } th dport 53 accept" \
    "output queries to the local dnsmasq"
assert_contains "$output" "meta l4proto { tcp, udp } th dport { 53, 853 } drop" \
    "output drops other resolvers"
assert_contains "$output" "oif \"lo\" accept" "output loopback"
assert_contains "$output" "jump egress_rules" "output uses the shared egress rules"
assert_before "$output" "ct state established,related accept" "th dport { 53, 853 } drop" \
    "established before DNS drop"
assert_before "$output" "meta skuid { 0, 101 } accept" "th dport { 53, 853 } drop" \
    "dnsmasq uid before DNS drop"
# Docker's embedded DNS listens on 127.0.0.11 at a random port too (DNAT
# target): only dnsmasq may talk to that address at all.
assert_contains "$output" "ip daddr 127.0.0.11 meta skuid != 101 drop" \
    "output drops everything to 127.0.0.11 except dnsmasq"
assert_before "$output" "ct state established,related accept" "ip daddr 127.0.0.11 meta skuid != 101 drop" \
    "established (replies) before the 127.0.0.11 drop"
assert_before "$output" "ip daddr 127.0.0.11 meta skuid != 101 drop" "meta skuid { 0, 101 } accept" \
    "127.0.0.11 drop before the port 53 uid exemption (root reaches 127.0.0.11 only redirected)"
assert_before "$output" "ip daddr 127.0.0.11 meta skuid != 101 drop" "oif \"lo\" accept" \
    "127.0.0.11 drop before loopback accept"
# uid exemption scope: one port-53 accept and the 127.0.0.11 drop, nothing else.
assert_eq 3 "$(count_lines "$(chain_of "$out" output)" "skuid")" "exactly three skuid rules in the filter output chain"
assert_eq 5 "$(count_lines "$out" "skuid")" "plus the two root (uid 0) redirects of root_dns"
# NAT runs after the filter output chain (nat chains hook in at -100 whatever
# their priority), so root's queries to the upstreams (also 127.0.0.11) pass
# here and root_dns sends them to dnsmasq.
assert_contains "$output" "meta skuid 0 ip daddr @dns_upstream4 meta l4proto { tcp, udp } th dport 53 accept" \
    "output: root to an IPv4 upstream passes (redirected by root_dns)"
assert_before "$output" "meta skuid 0 ip daddr @dns_upstream4" "ip daddr 127.0.0.11 meta skuid != 101 drop" \
    "output: the upstream pass comes before the 127.0.0.11 drop"
assert_eq 1 "$(count_lines "$out" "skuid { 0, 101 }")" "one uid exemption rule"
assert_eq 1 "$(printf '%s\n' "$out" | grep -F "skuid { 0, 101 }" | grep -c -F "th dport 53 meta")" \
    "uid exemption only for port 53"
assert_not_contains "$(chain_of "$out" forward)" "skuid" "forward has no uid exemption"
# Neighbor discovery only with hop limit 255 (link-local, RFC 4861); MLD
# only with hop limit 1 (RFC 3810).
nd_lines="$(printf '%s\n' "$out" | grep -E 'nd-(router|neighbor)-')"
assert_eq 2 "$(printf '%s\n' "$nd_lines" | grep -c .)" "ND rule in output and input"
assert_eq 2 "$(printf '%s\n' "$nd_lines" | grep -c -F 'ip6 hoplimit 255 accept')" "ND rules need hop limit 255"
mld_lines="$(printf '%s\n' "$out" | grep -E 'mld')"
assert_eq 2 "$(printf '%s\n' "$mld_lines" | grep -c .)" "MLD rule in output and input"
assert_eq 2 "$(printf '%s\n' "$mld_lines" | grep -c -F 'ip6 hoplimit 1 accept')" "MLD rules need hop limit 1"
assert_eq 0 "$(printf '%s\n' "$mld_lines" | grep -c -E 'nd-(router|neighbor)-')" "MLD and ND are separate rules"
assert_before "$output" "ip daddr 127.0.0.1 meta l4proto" "th dport { 53, 853 } drop" \
    "local dnsmasq before DNS drop"
# Docker's embedded DNS (127.0.0.11) is on loopback: the DNS drop must come
# before the loopback accept, or processes can bypass dnsmasq.
assert_before "$output" "th dport { 53, 853 } drop" "oif \"lo\" accept" \
    "DNS drop before loopback accept"
assert_before "$output" "oif \"lo\" accept" "jump egress_rules" "loopback before egress rules"

# input: loopback, established, ICMPv6
assert_contains "$input" "iif \"lo\" accept" "input loopback"
assert_contains "$input" "ct state established,related accept" "input established"
assert_contains "$input" "icmpv6 type {" "input essential ICMPv6"

# forward: established, DNS drop, egress rules
assert_contains "$forward" "ct state established,related accept" "forward established"
assert_contains "$forward" "meta l4proto { tcp, udp } th dport { 53, 853 } drop" \
    "forward drops other resolvers"
assert_before "$forward" "ct state established,related accept" "jump egress_rules" \
    "forward established before egress rules"
assert_before "$forward" "th dport { 53, 853 } drop" "jump egress_rules" \
    "forward DNS drop before egress rules"

# egress_rules: only the sets with empty lists
assert_eq 2 "$(printf '%s\n' "$egress" | grep -c -E 'accept|drop')" "empty lists: only the set rules"
assert_contains "$egress" "ip daddr @egress_allow4 accept" "egress_allow4 accept"
assert_contains "$egress" "ip6 daddr @egress_allow6 accept" "egress_allow6 accept"
assert_eq 0 "$(count_lines "$out" "saddr")" "empty lists: no ingress rules"

# --- fw_render_nft: policies ---
fw_reset
FW_EGRESS_POLICY=deny
out="$(fw_render_nft)"
assert_contains "$(chain_of "$out" output)" "policy drop;" "egress deny: output policy drop"
assert_contains "$(chain_of "$out" forward)" "policy drop;" "egress deny: forward policy drop"
assert_contains "$(chain_of "$out" input)" "policy accept;" "egress deny leaves input policy"
assert_contains "$(chain_of "$out" output)" "oif \"lo\" accept" "egress deny keeps loopback"
assert_contains "$(chain_of "$out" output)" "th dport { 53, 853 } drop" "egress deny keeps DNS lockdown"
fw_reset
FW_INGRESS_POLICY=deny
out="$(fw_render_nft)"
assert_contains "$(chain_of "$out" input)" "policy drop;" "ingress deny: input policy drop"
assert_contains "$(chain_of "$out" output)" "policy accept;" "ingress deny leaves output policy"

# --- fw_render_nft: docker-in-docker (nested containers on docker0, br-*) ---
fw_reset
FW_EGRESS_POLICY=deny
FW_INGRESS_POLICY=deny
FW_INGRESS_ALLOW="10.0.0.0/8"
out="$(fw_render_nft)"
output="$(chain_of "$out" output)"
input="$(chain_of "$out" input)"
forward="$(chain_of "$out" forward)"
nat="$(chain_of "$out" nested_dns)"
# Nested DNS: every port-53 query from a Docker bridge that is not meant for
# a container on a bridge goes to dnsmasq, which listens on the bridge
# addresses (redirect = primary address of the incoming interface).
assert_contains "$nat" "type nat hook prerouting priority -110; policy accept;" \
    "nested_dns: nat prerouting before Docker's DNAT, never drops"
assert_contains "$nat" 'iifname "docker0" meta l4proto { tcp, udp } th dport 53 redirect' \
    "nested_dns: DNS from the default bridge to dnsmasq"
assert_contains "$nat" 'iifname "br-*" meta l4proto { tcp, udp } th dport 53 redirect' \
    "nested_dns: DNS from user-defined networks to dnsmasq"
assert_contains "$nat" 'fib daddr oifname "docker0" return' "nested_dns: DNS servers on docker0 are not redirected"
assert_contains "$nat" 'fib daddr oifname "br-*" return' "nested_dns: DNS servers on br-* are not redirected"
assert_before "$nat" 'fib daddr oifname "docker0" return' 'iifname "docker0" meta l4proto' \
    "nested_dns: same-bridge exemption before the redirect"
assert_before "$nat" 'fib daddr oifname "br-*" return' 'iifname "docker0" meta l4proto' \
    "nested_dns: br-* exemption before the redirect"
assert_eq 2 "$(count_lines "$nat" " redirect")" "nested_dns: two redirects"
assert_not_contains "$nat" "dnat" "nested_dns: redirect only, no DNAT to other hosts"
assert_eq 4 "$(count_lines "$out" "th dport 53 redirect")" "redirects only in nested_dns and root_dns"
# input: DNS from nested containers to dnsmasq, nothing else from the bridges.
assert_contains "$input" 'iifname "docker0" meta l4proto { tcp, udp } th dport 53 accept' \
    "input: DNS from the default bridge"
assert_contains "$input" 'iifname "br-*" meta l4proto { tcp, udp } th dport 53 accept' \
    "input: DNS from user-defined networks"
assert_eq 2 "$(count_lines "$input" "iifname")" "input: only the two bridge DNS rules"
ingress="$(chain_of "$out" ingress_rules)"
assert_contains "$input" 'meta l4proto { tcp, udp } th dport 53 fib daddr . iif type != local drop' \
    "input: DNS to an address of another interface (bridge gateway via eth0) dropped"
assert_before "$input" 'iifname "br-*" meta l4proto' 'fib daddr . iif type != local drop' \
    "input: bridge DNS accepted before the strict-host DNS drop"
assert_before "$input" 'fib daddr . iif type != local drop' "jump ingress_rules" \
    "input: strict-host DNS drop before the ingress rules"
assert_before "$input" 'iifname "docker0"' "jump ingress_rules" "input: nested DNS before the ingress rules"
assert_contains "$ingress" "ip saddr 10.0.0.0/8 accept" "ingress_rules: the ingress list"
assert_not_contains "$ingress" "hook" "ingress_rules is a regular chain"
assert_eq "drop" "$(printf '%s\n' "$ingress" | grep -v -e '^[[:space:]]*}' | tail -n 1 | tr -d '[:space:]')" \
    "ingress_rules: ends with the ingress policy (deny), never falls through"
assert_contains "$input" "policy drop;" "ingress deny still drops the rest"
# forward: traffic within the bridges, before the DNS drop and egress rules.
assert_contains "$forward" 'iifname "docker0" oifname "docker0" accept' "forward: within the default bridge"
assert_contains "$forward" 'iifname "br-*" oifname "br-*" accept' "forward: within user-defined networks"
assert_before "$forward" "ct state established,related accept" 'iifname "docker0" oifname "docker0" accept' \
    "forward: established first"
assert_before "$forward" 'iifname "br-*" oifname "br-*" accept' "th dport { 53, 853 } drop" \
    "forward: bridge-local traffic before the DNS drop"
assert_before "$forward" "th dport { 53, 853 } drop" "jump egress_rules" "forward: DNS drop before egress rules"
# Inbound to nested containers (published ports via Docker's DNAT, or routed
# to their IPs) from anywhere but a bridge follows the ingress rules.
assert_contains "$forward" 'iifname != "docker0" iifname != "br-*" oifname "docker0" jump ingress_rules' \
    "forward: inbound to the default bridge uses the ingress rules"
assert_contains "$forward" 'iifname != "docker0" iifname != "br-*" oifname "br-*" jump ingress_rules' \
    "forward: inbound to user-defined networks uses the ingress rules"
assert_before "$forward" 'iifname "br-*" oifname "br-*" accept' 'oifname "docker0" jump ingress_rules' \
    "forward: bridge-local traffic before the ingress jump"
assert_before "$forward" 'oifname "br-*" jump ingress_rules' "th dport { 53, 853 } drop" \
    "forward: ingress jump before the DNS drop (inbound DNS to a nested server is ingress)"
assert_eq 4 "$(count_lines "$forward" "iifname")" "forward: no other interface exceptions"
assert_contains "$forward" "policy drop;" "forward: egress deny drops the rest"
# output: this container to its nested containers (also docker-proxy for
# published ports), after the DNS drop.
assert_contains "$output" 'oifname "docker0" accept' "output: to the default bridge"
assert_contains "$output" 'oifname "br-*" accept' "output: to user-defined networks"
assert_before "$output" "th dport { 53, 853 } drop" 'oifname "docker0" accept' \
    "output: DNS drop before the bridge accept"
assert_before "$output" 'oifname "br-*" accept' "jump egress_rules" "output: bridges before egress rules"
assert_eq 2 "$(count_lines "$output" "oifname")" "output: no other interface exceptions"
assert_eq 0 "$(count_lines "$out" "192.168.")" "no private ranges hardcoded"
assert_eq 0 "$(count_lines "$out" "172.")" "no Docker subnets hardcoded"

# --- fw_render_nft: root's queries to dnsmasq's upstreams go to dnsmasq ---
# dockerd (root) forwards the DNS of nested containers from this namespace to
# the nameservers it read from resolv.conf; for containers started before the
# entrypoint (restart policies) those are dnsmasq's upstreams.
root_dns="$(chain_of "$out" root_dns)"
assert_contains "$out" "set dns_upstream4 {" "dns_upstream4 set declared"
assert_contains "$out" "set dns_upstream6 {" "dns_upstream6 set declared"
assert_contains "$root_dns" "type nat hook output priority -120; policy accept;" \
    "root_dns: nat output before the filter output chain (-110) and Docker's DNAT (-100)"
assert_contains "$root_dns" "meta skuid 0 ip daddr @dns_upstream4 meta l4proto { tcp, udp } th dport 53 redirect" \
    "root_dns: root to an IPv4 upstream goes to dnsmasq"
assert_contains "$root_dns" "meta skuid 0 ip6 daddr @dns_upstream6 meta l4proto { tcp, udp } th dport 53 redirect" \
    "root_dns: root to an IPv6 upstream goes to dnsmasq"
assert_eq 2 "$(count_lines "$root_dns" " redirect")" "root_dns: two rules"
assert_eq 2 "$(count_lines "$root_dns" "meta skuid 0 ")" "root_dns: root only (dnsmasq and other users untouched)"
assert_eq 0 "$(printf '%s\n' "$out" | grep -E '^[[:space:]]*elements' | grep -c .)" \
    "upstream sets are filled at start, not at build"

# --- fw_render_upstream_elements ---
out="$(fw_render_upstream_elements 127.0.0.11 2001:db8::53 10.0.0.2)"
assert_eq "add element inet firewall dns_upstream4 { 127.0.0.11, 10.0.0.2 }" \
    "$(printf '%s\n' "$out" | grep dns_upstream4)" "IPv4 upstreams in one element command"
assert_eq "add element inet firewall dns_upstream6 { 2001:db8::53 }" \
    "$(printf '%s\n' "$out" | grep dns_upstream6)" "IPv6 upstreams in one element command"
assert_eq 2 "$(printf '%s\n' "$out" | grep -c .)" "two commands"
out="$(fw_render_upstream_elements 192.168.65.7)"
assert_eq "add element inet firewall dns_upstream4 { 192.168.65.7 }" "$out" "no command for an empty family"
assert_eq "" "$(fw_render_upstream_elements)" "no upstreams: nothing"
assert_fails "invalid upstream rejected" sub_upstream 'x; flush ruleset'
assert_fails "CIDR rejected" sub_upstream 10.0.0.0/8

# --- fw_render_nft: most specific IP/CIDR wins ---
fw_reset
FW_EGRESS_DENY="10.0.0.0/8"
FW_EGRESS_ALLOW="10.1.2.3"
egress="$(chain_of "$(fw_render_nft)" egress_rules)"
assert_before "$egress" "ip daddr 10.1.2.3 accept" "ip daddr 10.0.0.0/8 drop" \
    "narrower allow precedes wider deny"
assert_before "$egress" "ip daddr 10.0.0.0/8 drop" "ip daddr @egress_allow4 accept" \
    "explicit deny precedes learned domain IPs"

fw_reset
FW_EGRESS_DENY="10.1.2.3"
FW_EGRESS_ALLOW="10.0.0.0/8"
egress="$(chain_of "$(fw_render_nft)" egress_rules)"
assert_before "$egress" "ip daddr 10.1.2.3 drop" "ip daddr 10.0.0.0/8 accept" \
    "narrower deny precedes wider allow"

fw_reset
FW_EGRESS_DENY="1.2.3.4"
FW_EGRESS_ALLOW="1.2.3.4"
egress="$(chain_of "$(fw_render_nft)" egress_rules)"
assert_before "$egress" "ip daddr 1.2.3.4 drop" "ip daddr 1.2.3.4 accept" \
    "identical entry: drop before accept"

fw_reset
FW_EGRESS_DENY="192.168.0.0/16, 172.16.0.0/12 ,10.0.0.0/8"
FW_EGRESS_ALLOW="192.168.1.0/24"
egress="$(chain_of "$(fw_render_nft)" egress_rules)"
assert_before "$egress" "192.168.1.0/24 accept" "192.168.0.0/16 drop" "/24 before /16"
assert_before "$egress" "192.168.0.0/16 drop" "172.16.0.0/12 drop" "/16 before /12"
assert_before "$egress" "172.16.0.0/12 drop" "10.0.0.0/8 drop" "/12 before /8"

fw_reset
FW_EGRESS_DENY="1.2.3.4,1.2.3.4 , 1.2.3.4"
egress="$(chain_of "$(fw_render_nft)" egress_rules)"
assert_eq 1 "$(count_lines "$egress" "ip daddr 1.2.3.4 drop")" "duplicate entries rendered once"

fw_reset
FW_EGRESS_DENY="example.com"
FW_EGRESS_ALLOW="npmjs.org, 1.1.1.1"
out="$(fw_render_nft)"
assert_not_contains "$out" "example.com" "domains are not nft rules"
assert_not_contains "$out" "npmjs.org" "allowed domains are not nft rules"
assert_contains "$(chain_of "$out" egress_rules)" "ip daddr 1.1.1.1 accept" "IP next to a domain"

# --- fw_render_nft: IPv6 ---
fw_reset
FW_EGRESS_DENY="2001:db8::/32"
FW_EGRESS_ALLOW="2001:DB8::1"
egress="$(chain_of "$(fw_render_nft)" egress_rules)"
assert_contains "$egress" "ip6 daddr 2001:db8::/32 drop" "IPv6 CIDR deny uses ip6 daddr"
assert_contains "$egress" "ip6 daddr 2001:db8::1 accept" "IPv6 allow uses ip6 daddr, lowercased"
assert_before "$egress" "ip6 daddr 2001:db8::1 accept" "ip6 daddr 2001:db8::/32 drop" \
    "IPv6: narrower allow precedes wider deny"
assert_before "$egress" "ip6 daddr 2001:db8::/32 drop" "ip6 daddr @egress_allow6 accept" \
    "IPv6: explicit deny precedes learned domain IPs"
assert_not_contains "$egress" "ip daddr 2001" "IPv6 entries never use ip daddr"

# --- fw_render_nft: ingress ---
fw_reset
FW_INGRESS_POLICY=deny
FW_INGRESS_ALLOW="10.0.0.5, fd00::/8"
FW_INGRESS_DENY="10.0.0.0/8,10.0.0.5"
out="$(fw_render_nft)"
input="$(chain_of "$out" input)"
ingress="$(chain_of "$out" ingress_rules)"
assert_contains "$ingress" "ip saddr 10.0.0.5 accept" "ingress allow uses ip saddr"
assert_contains "$ingress" "ip6 saddr fd00::/8 accept" "ingress IPv6 uses ip6 saddr"
assert_before "$ingress" "ip saddr 10.0.0.5 drop" "ip saddr 10.0.0.5 accept" \
    "ingress identical entry: drop before accept"
assert_before "$ingress" "ip saddr 10.0.0.5 accept" "ip saddr 10.0.0.0/8 drop" \
    "ingress narrower allow precedes wider deny"
assert_before "$ingress" "ip saddr 10.0.0.0/8 drop" "ip6 saddr fd00::/8 accept" "ingress rules keep their order"
assert_eq 0 "$(count_lines "$input" "saddr")" "input: the ingress list lives in ingress_rules only"
assert_eq 0 "$(count_lines "$(chain_of "$out" forward)" "saddr")" "forward: the ingress list only via ingress_rules"
assert_eq 1 "$(count_lines "$input" "jump ingress_rules")" "input uses the ingress rules once"
assert_before "$input" "icmpv6 type {" "jump ingress_rules" "ingress rules after ICMPv6"
assert_eq "jump ingress_rules" "$(printf '%s\n' "$input" | grep -v -e '^[[:space:]]*}' | tail -n 1 | sed 's/^[[:space:]]*//')" \
    "input: the ingress rules are the last rule"
assert_eq "drop" "$(printf '%s\n' "$ingress" | grep -v -e '^[[:space:]]*}' | tail -n 1 | tr -d '[:space:]')" \
    "ingress deny: ingress_rules ends with drop"
assert_not_contains "$(chain_of "$out" egress_rules)" "saddr" "ingress not in egress rules"
fw_reset
ingress="$(chain_of "$(fw_render_nft)" ingress_rules)"
assert_eq "accept" "$(printf '%s\n' "$ingress" | grep -v -e '^[[:space:]]*}' | tail -n 1 | tr -d '[:space:]')" \
    "ingress allow: ingress_rules ends with accept"
assert_eq 1 "$(printf '%s\n' "$ingress" | grep -c -E 'accept|drop')" "ingress allow, empty lists: only the verdict"

# --- fw_render_nft: dnsmasq uid ---
fw_reset
FW_DNSMASQ_UID=""
assert_fails "fw_render_nft needs FW_DNSMASQ_UID" sub_nft
FW_DNSMASQ_UID="dnsmasq"
assert_fails "fw_render_nft rejects a non-numeric uid" sub_nft
unset FW_DNSMASQ_UID
assert_fails "fw_render_nft rejects an unset uid" sub_nft
FW_DNSMASQ_UID=0
assert_fails "fw_render_nft rejects uid 0 (dnsmasq never runs as root)" sub_nft
fw_reset
FW_EGRESS_POLICY=block
assert_fails "fw_render_nft rejects an invalid policy" sub_nft

# --- fw_render_dnsmasq: base config ---
fw_reset
out="$(fw_render_dnsmasq 127.0.0.11)"
# Loopback plus the Docker bridges of docker-in-docker (nested containers);
# bind-dynamic binds bridges created after the start.
for line in no-resolv listen-address=127.0.0.1 interface=docker0 'interface=br-*' bind-dynamic user=dnsmasq; do
    assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F -- "$line")" "dnsmasq base line $line"
done
assert_not_contains "$out" "bind-interfaces" "dnsmasq: bind-dynamic replaces bind-interfaces"
assert_eq 2 "$(count_lines "$out" "interface=")" "dnsmasq: no other interfaces"
assert_eq 1 "$(count_lines "$out" "listen-address=")" "dnsmasq: one listen address"

# --- fw_render_dnsmasq: policy allow ---
fw_reset
out="$(fw_render_dnsmasq 127.0.0.11 2001:db8::53)"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F 'server=127.0.0.11')" "allow: server= upstream 1"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F 'server=2001:db8::53')" "allow: server= upstream 2"
assert_not_contains "$out" "address=/#/" "allow: no catch-all NXDOMAIN"
assert_not_contains "$out" "server=//" "allow: no unqualified-only server"

# --- fw_render_dnsmasq: policy deny ---
fw_reset
FW_EGRESS_POLICY=deny
FW_EGRESS_ALLOW="npmjs.org"
out="$(fw_render_dnsmasq 127.0.0.11 10.0.0.2)"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F 'address=/#/')" "deny: catch-all NXDOMAIN"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F 'server=//127.0.0.11')" "deny: unqualified names upstream 1"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F 'server=//10.0.0.2')" "deny: unqualified names upstream 2"
assert_eq 0 "$(printf '%s\n' "$out" | grep -c -x -F 'server=127.0.0.11')" "deny: no catch-all server"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F 'server=/npmjs.org/127.0.0.11')" "deny: allowed domain upstream 1"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F 'server=/npmjs.org/10.0.0.2')" "deny: allowed domain upstream 2"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F \
    'nftset=/npmjs.org/4#inet#firewall#egress_allow4,6#inet#firewall#egress_allow6')" \
    "deny: allowed domain feeds the sets"

# --- fw_render_dnsmasq: most specific domain wins ---
fw_reset
FW_EGRESS_DENY="example.com"
FW_EGRESS_ALLOW="This.Example.COM"
out="$(fw_render_dnsmasq 127.0.0.11)"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F 'address=/example.com/')" "denied domain NXDOMAIN"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F 'server=/this.example.com/127.0.0.11')" \
    "allowed subdomain forwarded, lowercased"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F \
    'nftset=/this.example.com/4#inet#firewall#egress_allow4,6#inet#firewall#egress_allow6')" \
    "allowed subdomain feeds the sets"
assert_not_contains "$out" "server=/example.com/" "denied domain is not forwarded"
assert_not_contains "$out" "nftset=/example.com/" "denied domain has no IP set"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F 'server=127.0.0.11')" "allow policy forwards the rest"

# identical domain on both lists: deny wins
fw_reset
FW_EGRESS_DENY="example.com"
FW_EGRESS_ALLOW="EXAMPLE.com"
out="$(fw_render_dnsmasq 127.0.0.11)"
assert_eq 1 "$(printf '%s\n' "$out" | grep -c -x -F 'address=/example.com/')" "identical domain denied"
assert_not_contains "$out" "server=/example.com/" "identical domain not forwarded"
assert_not_contains "$out" "nftset=/example.com/" "identical domain not in the sets"

# duplicates and IPs
fw_reset
FW_EGRESS_ALLOW="npmjs.org,NPMJS.org, npmjs.org, 1.2.3.4, 2001:db8::/32"
FW_EGRESS_DENY="evil.example, Evil.Example, 10.0.0.0/8"
out="$(fw_render_dnsmasq 127.0.0.11)"
assert_eq 1 "$(count_lines "$out" "nftset=/npmjs.org/")" "duplicate allowed domain rendered once"
assert_eq 1 "$(count_lines "$out" "server=/npmjs.org/")" "duplicate allowed domain forwarded once"
assert_eq 1 "$(count_lines "$out" "address=/evil.example/")" "duplicate denied domain rendered once"
assert_not_contains "$out" "1.2.3.4" "IPs are not dnsmasq entries"
assert_not_contains "$out" "10.0.0.0" "CIDRs are not dnsmasq entries"
assert_not_contains "$out" "2001:db8::/32" "IPv6 CIDRs are not dnsmasq entries"

# --- fw_render_dnsmasq: upstreams ---
fw_reset
assert_fails "fw_render_dnsmasq needs an upstream" sub_dnsmasq
for bad in foo 1.2.3.4/8 2001:db8::/64 127.0.0.1 "" $'1.2.3.4\nserver=9.9.9.9' 'server=1.1.1.1' \
    0.0.0.0 :: ::0 0::0 0:0:0:0:0:0:0:0 ::1 0::1 0:0:0:0:0:0:0:1 ::0001; do
    assert_fails "fw_render_dnsmasq rejects upstream [$bad]" sub_dnsmasq "$bad"
done
assert_fails "fw_render_dnsmasq rejects a bad second upstream" sub_dnsmasq 127.0.0.11 foo
assert_ok "fw_render_dnsmasq accepts IPv6 upstream" sub_dnsmasq 2001:db8::53
assert_ok "fw_render_dnsmasq accepts Docker's embedded DNS" sub_dnsmasq 127.0.0.11
for good in 1:: 1::1 ::10 ::100 127.0.0.2 10.0.0.1; do
    assert_ok "fw_render_dnsmasq accepts upstream [$good]" sub_dnsmasq "$good"
done
FW_EGRESS_POLICY=block
assert_fails "fw_render_dnsmasq rejects an invalid policy" sub_dnsmasq 127.0.0.11
out="$( (fw_render_dnsmasq foo) 2>&1 >/dev/null || true)"
assert_contains "$out" "(!) firewall:" "upstream error uses fw_err format"


# --- fw_render_lockdown ---
# Works without any FW_* option (the lock-down must load even when the
# options or the generated files are broken).
unset FW_EGRESS_POLICY FW_INGRESS_POLICY FW_EGRESS_ALLOW FW_EGRESS_DENY \
    FW_INGRESS_ALLOW FW_INGRESS_DENY FW_LOCK_SUDO FW_DNSMASQ_UID
assert_ok "fw_render_lockdown needs no options" fw_render_lockdown
out="$(fw_render_lockdown)"
assert_eq "table inet firewall" "$(printf '%s\n' "$out" | grep -v -e '^#' -e '^$' | sed -n 1p)" \
    "lock-down starts by creating the table"
assert_eq "delete table inet firewall" "$(printf '%s\n' "$out" | grep -v -e '^#' -e '^$' | sed -n 2p)" \
    "then deletes it, so it replaces the normal ruleset atomically"
assert_contains "$out" "table inet firewall {" "lock-down: full table definition follows"
input="$(chain_of "$out" input)"
output="$(chain_of "$out" output)"
forward="$(chain_of "$out" forward)"
assert_contains "$input" "type filter hook input priority 0; policy drop;" "lock-down: input drops"
assert_contains "$output" "type filter hook output priority -110; policy drop;" \
    "lock-down: output drops, before Docker's DNAT like the normal ruleset"
assert_contains "$forward" "type filter hook forward priority 0; policy drop;" "lock-down: forward drops"
assert_contains "$input" 'iif "lo" accept' "lock-down: loopback in"
assert_contains "$output" 'oif "lo" accept' "lock-down: loopback out"
assert_contains "$output" "ip daddr 127.0.0.11 drop" \
    "lock-down: Docker's embedded DNS unreachable for every uid (no DNS channel out)"
assert_before "$output" "ip daddr 127.0.0.11 drop" 'oif "lo" accept' \
    "lock-down: 127.0.0.11 dropped before loopback is accepted"
assert_not_contains "$output" "skuid" "lock-down: no uid exemption"
assert_eq 2 "$(count_lines "$out" "accept")" "lock-down: loopback is the only accept"
assert_not_contains "$forward" "accept" "lock-down: nothing is forwarded"
assert_not_contains "$out" "established" "lock-down: open connections are cut too"
assert_eq 0 "$(printf '%s\n' "$out" | grep -c -E '^[[:space:]]*set ')" "lock-down: no sets"
assert_eq 3 "$(count_lines "$out" "policy drop;")" "lock-down: all three hooks drop"
assert_not_contains "$out" "nat" "lock-down: no nested DNS redirect"
assert_not_contains "$out" "docker0" "lock-down: no bridge exceptions"

assert_done
