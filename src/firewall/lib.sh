#!/usr/bin/env bash
# Helper functions for the firewall feature. Sourcing this file has no side
# effects. Used by install.sh at build time and, later, by the container-start
# entrypoint. Unit tested in test/firewall/unit/.

# fw_err <message>: error message on stderr, in the repo's "(!) <id>: ..."
# format, then exit 1.
fw_err() {
    printf '(!) firewall: %s\n' "$*" >&2
    exit 1
}

# fw_split <list>: prints the entries of a list separated by commas or newlines,
# one per line, trimmed; empty entries are skipped.
fw_split() {
    local list="${1:-}" entry
    local -a entries
    list="${list//$'\n'/,}"
    IFS=',' read -r -a entries <<<"$list"
    for entry in "${entries[@]+"${entries[@]}"}"; do
        entry="${entry#"${entry%%[![:space:]]*}"}"
        entry="${entry%"${entry##*[![:space:]]}"}"
        [ -n "$entry" ] && printf '%s\n' "$entry"
    done
    return 0
}

# fw_prefix <entry>: prints the prefix length of an IP or CIDR ("/n"), else 32
# (no "/", IPv4 or domain) or 128 (IPv6).
fw_prefix() {
    local entry="${1:-}"
    case "$entry" in
        */*) echo "${entry##*/}" ;;
        *:*) echo 128 ;;
        *) echo 32 ;;
    esac
}

# fw_is_number <string> <max>: true if <string> is a decimal number without
# sign or leading zeros (at most 3 digits) in 0..<max>.
fw_is_number() {
    case "$1" in
        '' | *[!0-9]* | 0?*) return 1 ;;
    esac
    [ "${#1}" -le 3 ] && [ "$((10#$1))" -le "$2" ]
}

# fw_valid_ip4 <addr>: dotted quad with four octets in 0..255.
fw_valid_ip4() {
    local -a octets
    local o
    IFS='.' read -r -a octets <<<"$1"
    [ "${#octets[@]}" -eq 4 ] || return 1
    case "$1" in *. | .*) return 1 ;; esac
    for o in "${octets[@]}"; do
        fw_is_number "$o" 255 || return 1
    done
}

# fw_valid_ip6 <addr>: hex groups of at most 4 digits, at most one "::", at
# most 8 groups (exactly 8 without "::").
fw_valid_ip6() {
    local addr="$1" g part n=0 head tail
    local -a groups
    case "$addr" in
        '' | *[!0-9a-fA-F:]* | *:::*) return 1 ;;
    esac
    case "$addr" in
        *::*::*) return 1 ;;
        *::*)
            head="${addr%%::*}"
            tail="${addr#*::}"
            ;;
        *)
            head="$addr"
            tail=""
            ;;
    esac
    # Neither side may start or end with a lone ":".
    case "$head" in :* | *:) return 1 ;; esac
    case "$tail" in :* | *:) return 1 ;; esac
    for part in "$head" "$tail"; do
        [ -n "$part" ] || continue
        IFS=':' read -r -a groups <<<"$part"
        for g in "${groups[@]}"; do
            [ -n "$g" ] && [ "${#g}" -le 4 ] || return 1
            n=$((n + 1))
        done
    done
    case "$addr" in
        *::*) [ "$n" -le 7 ] ;;
        *) [ "$n" -eq 8 ] ;;
    esac
}

# fw_valid_domain <name>: dot-separated labels of letters, digits and "-",
# 1..63 chars, not starting or ending with "-". No wildcards, no trailing dot.
fw_valid_domain() {
    local -a labels
    local l
    case "$1" in '' | .* | *. | *..*) return 1 ;; esac
    IFS='.' read -r -a labels <<<"$1"
    for l in "${labels[@]}"; do
        [ -n "$l" ] && [ "${#l}" -le 63 ] || return 1
        case "$l" in
            -* | *- | *[!0-9a-zA-Z-]*) return 1 ;;
        esac
    done
}

# fw_kind <entry>: prints "ip4", "ip6" or "domain" (CIDR is allowed for ip4
# and ip6); returns 1 if the entry is invalid. Entries made only of digits and
# dots are IPv4 (so "300.1.1.1" is invalid, not a domain); entries with ":"
# are IPv6.
fw_kind() {
    local entry="${1:-}" addr prefix
    # Whitespace (including newlines) never belongs in an entry.
    case "$entry" in *[[:space:]]*) return 1 ;; esac
    case "$entry" in
        */*)
            addr="${entry%%/*}"
            prefix="${entry#*/}"
            ;;
        *)
            addr="$entry"
            prefix=""
            ;;
    esac
    [ -n "$addr" ] || return 1
    case "$addr" in
        *:*)
            fw_valid_ip6 "$addr" || return 1
            if [ "$addr" != "$entry" ]; then
                fw_is_number "$prefix" 128 || return 1
            fi
            echo ip6
            ;;
        *[!0-9.]* | '')
            # A domain cannot have a prefix.
            [ "$addr" = "$entry" ] || return 1
            fw_valid_domain "$addr" || return 1
            echo domain
            ;;
        *)
            fw_valid_ip4 "$addr" || return 1
            if [ "$addr" != "$entry" ]; then
                fw_is_number "$prefix" 32 || return 1
            fi
            echo ip4
            ;;
    esac
}

# fw_validate: checks the FW_* options; exits 1 via fw_err on the first error.
fw_validate() {
    local name var entry kind
    for var in FW_EGRESS_POLICY FW_INGRESS_POLICY; do
        case "${!var:-}" in
            allow | deny) ;;
            *) fw_err "$var must be 'allow' or 'deny', got '${!var:-}'" ;;
        esac
    done
    case "${FW_LOCK_SUDO:-}" in
        true | false) ;;
        *) fw_err "FW_LOCK_SUDO must be 'true' or 'false', got '${FW_LOCK_SUDO:-}'" ;;
    esac
    for name in EGRESS_ALLOW EGRESS_DENY INGRESS_ALLOW INGRESS_DENY; do
        var="FW_$name"
        while IFS= read -r entry; do
            [ -n "$entry" ] || continue
            kind="$(fw_kind "$entry")" || fw_err "invalid entry in ${var}: $entry"
            case "$name:$kind" in
                INGRESS_*:domain) fw_err "ingress lists accept only IPs and CIDRs: $entry" ;;
            esac
        done < <(fw_split "${!var:-}")
    done
}

# fw_load_options: maps the option variables the devcontainer CLI passes to
# install.sh (EGRESSPOLICY, ...) to the FW_* variables, with the defaults of
# devcontainer-feature.json.
# shellcheck disable=SC2034 # the FW_* variables are read by the callers
fw_load_options() {
    FW_EGRESS_POLICY="${EGRESSPOLICY:-allow}"
    FW_EGRESS_ALLOW="${EGRESSALLOW:-}"
    FW_EGRESS_DENY="${EGRESSDENY:-}"
    FW_INGRESS_POLICY="${INGRESSPOLICY:-allow}"
    FW_INGRESS_ALLOW="${INGRESSALLOW:-}"
    FW_INGRESS_DENY="${INGRESSDENY:-}"
    FW_LOCK_SUDO="${LOCKSUDO:-true}"
}

# fw_entries <list> <kinds>: the entries of <list> whose kind (fw_kind) is one
# of the space-separated <kinds>, lowercased, without duplicates, in list
# order. Invalid entries are skipped; fw_validate rejects them first.
fw_entries() {
    local entry kind
    local -A seen=()
    while IFS= read -r entry; do
        entry="${entry,,}"
        kind="$(fw_kind "$entry")" || continue
        case " $2 " in *" $kind "*) ;; *) continue ;; esac
        [ -z "${seen[$entry]:-}" ] || continue
        seen[$entry]=1
        printf '%s\n' "$entry"
    done < <(fw_split "$1")
}

# fw_ip_rules <saddr|daddr> <allow-list> <deny-list>: one nft rule per IP or
# CIDR entry, most specific first: prefix length descending, and at the same
# prefix length drop before accept, so the identical entry on both lists is
# denied. Domains are skipped (dnsmasq handles them).
fw_ip_rules() {
    local entry family verdict list order
    for verdict in drop accept; do
        if [ "$verdict" = drop ]; then list="$3" order=0; else list="$2" order=1; fi
        while IFS= read -r entry; do
            case "$entry" in *:*) family=ip6 ;; *) family=ip ;; esac
            printf '%s\t%s\t%s %s %s %s\n' "$(fw_prefix "$entry")" "$order" \
                "$family" "$1" "$entry" "$verdict"
        done < <(fw_entries "$list" "ip4 ip6")
    done | LC_ALL=C sort -t "$(printf '\t')" -k1,1nr -k2,2n -k3 -u | cut -f3
}

# fw_policy <allow|deny>: the nft chain policy.
fw_policy() {
    if [ "$1" = deny ]; then echo drop; else echo accept; fi
}

# fw_block <line>...: prints each line indented one level (table body);
# empty lines stay empty.
fw_block() {
    local line
    for line in "$@"; do
        if [ -n "$line" ]; then printf '\t%s\n' "$line"; else echo; fi
    done
}

# fw_rules <rule>...: prints each rule indented for a chain body.
fw_rules() {
    local rule
    for rule in "$@"; do
        printf '\t\t%s\n' "$rule"
    done
}

# fw_render_nft: prints the nftables ruleset (table inet firewall) for the
# FW_* options. FW_DNSMASQ_UID is the numeric uid of the dnsmasq user, whose
# upstream DNS queries are the only ones allowed out. Exits via fw_err on
# invalid options.
fw_render_nft() {
    local uid="${FW_DNSMASQ_UID:-}" rule
    local established='ct state established,related accept'
    # Neighbor discovery is link-local only (hop limit 255, RFC 4861); MLD,
    # needed for the solicited-node multicast groups, uses hop limit 1.
    local nd='icmpv6 type { nd-router-solicit, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } ip6 hoplimit 255 accept'
    local mld='icmpv6 type { mld-listener-query, mld-listener-report, mld2-listener-report } ip6 hoplimit 1 accept'
    local dns_drop='meta l4proto { tcp, udp } th dport { 53, 853 } drop'
    fw_validate
    case "$uid" in
        '' | *[!0-9]* | 0*) fw_err "FW_DNSMASQ_UID must be the numeric non-root uid of dnsmasq, got '$uid'" ;;
    esac
    printf '%s\n' \
        '# Generated by the firewall devcontainer feature; do not edit.' \
        '# "nft -f" applies this file as one atomic transaction. The first two' \
        '# commands make reloading idempotent: create the table, then delete it.' \
        'table inet firewall' \
        'delete table inet firewall' \
        '' \
        'table inet firewall {'
    fw_block \
        '# IPs of allowed domains, added by dnsmasq (nftset) from its answers.' \
        'set egress_allow4 {' $'\ttype ipv4_addr' '}' \
        'set egress_allow6 {' $'\ttype ipv6_addr' '}' \
        '' \
        "# dnsmasq's upstream nameservers, added by the entrypoint at start." \
        'set dns_upstream4 {' $'\ttype ipv4_addr' '}' \
        'set dns_upstream6 {' $'\ttype ipv6_addr' '}' \
        '' \
        "# Root's queries to dnsmasq's upstreams go to dnsmasq instead: dockerd of" \
        '# docker-in-docker forwards the DNS of nested containers on user-defined' \
        '# networks from this namespace as root, to the nameservers resolv.conf' \
        '# had when the container started; for containers started before the' \
        '# entrypoint (restart policies) these are the upstreams. NAT runs after' \
        '# the filter output chain (nat chains hook in at -100), which lets these' \
        "# pass; priority -120 puts this chain before Docker's DNAT of 127.0.0.11." \
        '# dnsmasq itself (not root) still reaches the upstreams.' \
        'chain root_dns {'
    fw_rules 'type nat hook output priority -120; policy accept;' \
        'meta skuid 0 ip daddr @dns_upstream4 meta l4proto { tcp, udp } th dport 53 redirect' \
        'meta skuid 0 ip6 daddr @dns_upstream6 meta l4proto { tcp, udp } th dport 53 redirect'
    fw_block '}' '' \
        '# Egress IP/CIDR entries (most specific first), then the IPs of allowed' \
        '# domains. Shared by output and forward (docker-in-docker containers).' \
        'chain egress_rules {'
    while IFS= read -r rule; do
        fw_rules "$rule"
    done < <(fw_ip_rules daddr "${FW_EGRESS_ALLOW:-}" "${FW_EGRESS_DENY:-}")
    fw_rules 'ip daddr @egress_allow4 accept' 'ip6 daddr @egress_allow6 accept'
    fw_block '}' '' \
        '# Ingress IP/CIDR entries (most specific first), then the ingress policy:' \
        '# always a verdict, never falls through. Shared by input and forward' \
        '# (connections to nested containers, e.g. their published ports).' \
        'chain ingress_rules {'
    while IFS= read -r rule; do
        fw_rules "$rule"
    done < <(fw_ip_rules saddr "${FW_INGRESS_ALLOW:-}" "${FW_INGRESS_DENY:-}")
    fw_rules "$(fw_policy "${FW_INGRESS_POLICY:-}")"
    fw_block '}' '' \
        '# Priority -110: after conntrack (-200), before the DNAT (-100) of' \
        "# Docker's embedded DNS server 127.0.0.11, so the rules see the" \
        '# destination the process asked for. Only dnsmasq resolves; other' \
        '# resolvers are dropped, also on lo:' \
        '# - 127.0.0.11 (Docker, fixed address) also listens on random ports, the' \
        '#   DNAT targets, so only dnsmasq may reach that address at all.' \
        '# - Port 53 out: dnsmasq (its upstream queries) and root. Root because' \
        "#   dockerd's embedded resolver forwards to --dns servers from inside" \
        "#   the container's network namespace as uid 0 (resolv.conf servers from" \
        '#   the host namespace). A root remote user is no hard boundary anyway.' \
        "# - Root to dnsmasq's upstreams on port 53, also 127.0.0.11: redirected to" \
        '#   dnsmasq by root_dns.' \
        '# - Queries to dnsmasq on 127.0.0.1.' \
        '# Docker bridges (docker0, br-*) of docker-in-docker are local like lo:' \
        '# this container reaches its nested containers, also their published' \
        '# ports through docker-proxy.' \
        'chain output {'
    fw_rules "type filter hook output priority -110; policy $(fw_policy "${FW_EGRESS_POLICY:-}");" \
        "$established" \
        "$nd" \
        "$mld" \
        '# Redirected to dnsmasq by root_dns. IPv4 only: this rule exists to pass' \
        '# the 127.0.0.11 drop below; IPv6 upstreams pass via the uid-0 rule.' \
        'meta skuid 0 ip daddr @dns_upstream4 meta l4proto { tcp, udp } th dport 53 accept' \
        "ip daddr 127.0.0.11 meta skuid != $uid drop" \
        "meta l4proto { tcp, udp } th dport 53 meta skuid { 0, $uid } accept" \
        'ip daddr 127.0.0.1 meta l4proto { tcp, udp } th dport 53 accept' \
        "$dns_drop" \
        'oif "lo" accept' \
        'oifname "docker0" accept' \
        'oifname "br-*" accept' \
        'jump egress_rules'
    fw_block '}' '' \
        '# Nested containers (docker-in-docker): traffic within the Docker' \
        "# bridges stays local (Docker's own rules isolate its networks from each" \
        '# other); everything else they send passes the same egress rules.' \
        '# Connections to them from anywhere else (published ports through' \
        "# Docker's DNAT, or routed to their IPs) are ingress: the ingress rules." \
        'chain forward {'
    fw_rules "type filter hook forward priority 0; policy $(fw_policy "${FW_EGRESS_POLICY:-}");" \
        "$established" \
        'iifname "docker0" oifname "docker0" accept' \
        'iifname "br-*" oifname "br-*" accept' \
        'iifname != "docker0" iifname != "br-*" oifname "docker0" jump ingress_rules' \
        'iifname != "docker0" iifname != "br-*" oifname "br-*" jump ingress_rules' \
        "$dns_drop" \
        'jump egress_rules'
    fw_block '}' '' \
        '# DNS of nested containers: whichever resolver they ask (the public' \
        '# fallback dockerd gives them on the default bridge, the upstream of' \
        "# Docker's embedded DNS on user-defined networks), port 53 from a Docker" \
        '# bridge is redirected to dnsmasq, which listens on the bridge addresses.' \
        '# Not redirected: DNS servers running in nested containers (their own' \
        "# upstream queries are). Priority -110: before Docker's DNAT (-100)." \
        'chain nested_dns {'
    fw_rules 'type nat hook prerouting priority -110; policy accept;' \
        'fib daddr oifname "docker0" return' \
        'fib daddr oifname "br-*" return' \
        'iifname "docker0" meta l4proto { tcp, udp } th dport 53 redirect' \
        'iifname "br-*" meta l4proto { tcp, udp } th dport 53 redirect'
    fw_block '}' '' \
        '# From the Docker bridges only DNS to dnsmasq (see nested_dns); other' \
        '# traffic of nested containers to this one follows the ingress rules.' \
        '# DNS to an address of another interface is dropped (strict host): the' \
        '# dnsmasq on the bridge gateways is not reachable from eth0.' \
        'chain input {'
    fw_rules "type filter hook input priority 0; policy $(fw_policy "${FW_INGRESS_POLICY:-}");" \
        'iif "lo" accept' \
        "$established" \
        "$nd" \
        "$mld" \
        'iifname "docker0" meta l4proto { tcp, udp } th dport 53 accept' \
        'iifname "br-*" meta l4proto { tcp, udp } th dport 53 accept' \
        'meta l4proto { tcp, udp } th dport 53 fib daddr . iif type != local drop' \
        'jump ingress_rules'
    printf '%s\n' $'\t}' '}'
}

# fw_self_address <ip>: true for addresses that reach this container instead
# of an upstream resolver: 127.0.0.1 (dnsmasq), 0.0.0.0, :: and ::1, in any
# spelling. Docker's embedded DNS 127.0.0.11 is a valid upstream.
fw_self_address() {
    case "$1" in
        127.0.0.1 | 0.0.0.0) return 0 ;;
        *:*) ;;
        *) return 1 ;;
    esac
    # :: is all zero groups; ::1 has last group 1 and all others zero.
    [ -z "${1//[0:]/}" ] && return 0
    case "${1##*:}" in
        1 | 0*1) [ -z "$(printf '%s' "${1%:*}" | tr -d '0:')" ] ;;
        *) return 1 ;;
    esac
}

# fw_render_dnsmasq <upstream>...: prints the dnsmasq config for the FW_*
# options; <upstream> are the container's original nameservers (IPs).
# dnsmasq picks the most specific matching domain, so an allowed subdomain of
# a denied domain resolves. The identical domain on both lists is denied.
# Exits via fw_err on invalid options or upstreams.
fw_render_dnsmasq() {
    local up d
    local -A denied=()
    fw_validate
    [ "$#" -gt 0 ] || fw_err "no upstream nameserver for dnsmasq"
    for up in "$@"; do
        case "$(fw_kind "$up")" in
            ip4 | ip6) ;;
            *) fw_err "invalid upstream nameserver: '$up'" ;;
        esac
        case "$up" in
            */*) fw_err "invalid upstream nameserver: '$up'" ;;
        esac
        if fw_self_address "$up"; then
            fw_err "upstream nameserver $up would be dnsmasq itself or this container"
        fi
    done
    printf '%s\n' '# Generated by the firewall devcontainer feature; do not edit.' \
        no-resolv listen-address=127.0.0.1 \
        '# The Docker bridges of docker-in-docker, for nested containers (nft' \
        '# chain nested_dns); bind-dynamic also binds bridges created later.' \
        interface=docker0 'interface=br-*' bind-dynamic user=dnsmasq \
        '# Denied domains and their subdomains: NXDOMAIN.'
    while IFS= read -r d; do
        denied[$d]=1
        printf 'address=/%s/\n' "$d"
    done < <(fw_entries "${FW_EGRESS_DENY:-}" domain)
    echo '# Allowed domains: forwarded, their IPs added to the egress_allow sets.'
    while IFS= read -r d; do
        [ -z "${denied[$d]:-}" ] || continue
        for up in "$@"; do
            printf 'server=/%s/%s\n' "$d" "$up"
        done
        printf 'nftset=/%s/4#inet#firewall#egress_allow4,6#inet#firewall#egress_allow6\n' "$d"
    done < <(fw_entries "${FW_EGRESS_ALLOW:-}" domain)
    if [ "${FW_EGRESS_POLICY:-}" = deny ]; then
        echo '# Policy deny: NXDOMAIN for everything else, except unqualified names.'
        echo 'address=/#/'
        for up in "$@"; do
            printf 'server=//%s\n' "$up"
        done
    else
        echo '# Policy allow: everything else is forwarded.'
        for up in "$@"; do
            printf 'server=%s\n' "$up"
        done
    fi
}

# fw_render_upstream_elements <upstream>...: prints the nft commands that add
# dnsmasq's upstream nameservers (plain IPs) to the sets dns_upstream4/6, one
# command per non-empty family. The entrypoint appends them to the ruleset in
# the same "nft -f" transaction. Exits via fw_err on an invalid upstream.
fw_render_upstream_elements() {
    local up
    local -a v4=() v6=()
    for up in "$@"; do
        case "$up" in */*) fw_err "invalid upstream nameserver: '$up'" ;; esac
        case "$(fw_kind "$up")" in
            ip4) v4+=("$up") ;;
            ip6) v6+=("$up") ;;
            *) fw_err "invalid upstream nameserver: '$up'" ;;
        esac
    done
    if [ "${#v4[@]}" -gt 0 ]; then
        printf 'add element inet firewall dns_upstream4 { %s }\n' "$(fw_join ', ' "${v4[@]}")"
    fi
    if [ "${#v6[@]}" -gt 0 ]; then
        printf 'add element inet firewall dns_upstream6 { %s }\n' "$(fw_join ', ' "${v6[@]}")"
    fi
    return 0
}

# fw_join <separator> <item>...: prints the items joined by <separator>.
fw_join() {
    local sep="$1" out item
    shift
    out="$1"
    shift
    for item in "$@"; do out+="$sep$item"; done
    printf '%s' "$out"
}

# fw_render_lockdown: prints the lock-down ruleset the entrypoint loads when
# the firewall cannot start (fail closed): the same table inet firewall, with
# every packet dropped except loopback, so the container stays debuggable
# (docker exec) but has no network. Docker's embedded DNS 127.0.0.11 is on
# loopback but forwards out, so it is dropped for every uid. Needs no
# options; never fails.
fw_render_lockdown() {
    printf '%s\n' \
        '# Lock-down ruleset of the firewall devcontainer feature, loaded because' \
        '# the firewall could not start: only loopback traffic passes, except to' \
        "# Docker's embedded DNS 127.0.0.11 (it forwards queries out). The first" \
        '# two commands replace any loaded table atomically.' \
        'table inet firewall' \
        'delete table inet firewall' \
        '' \
        'table inet firewall {'
    fw_block 'chain input {'
    fw_rules 'type filter hook input priority 0; policy drop;' 'iif "lo" accept'
    fw_block '}' '' 'chain output {'
    fw_rules 'type filter hook output priority -110; policy drop;' \
        'ip daddr 127.0.0.11 drop' \
        'oif "lo" accept'
    fw_block '}' '' 'chain forward {'
    fw_rules 'type filter hook forward priority 0; policy drop;'
    printf '%s\n' $'\t}' '}'
}

# fw_start_id <stat-file>: the start time of a process (field 22 of
# /proc/<pid>/stat, clock ticks since boot), read after the last ")" because
# the command name may contain spaces and parentheses. The entrypoint writes
# the one of PID 1 into the ready marker, so a marker left over from an
# earlier start of the container never passes wait-ready.sh (which parses it
# the same way). Returns 1 if the file is missing or too short.
fw_start_id() {
    local line
    local -a fields
    line="$(cat "$1" 2>/dev/null)" || return 1
    case "$line" in *')'*) ;; *) return 1 ;; esac
    read -r -a fields <<<"${line##*)}"
    # fields[0] is field 3 (state), so field 22 is fields[19].
    [ "${#fields[@]}" -ge 20 ] || return 1
    case "${fields[19]}" in '' | *[!0-9]*) return 1 ;; esac
    printf '%s\n' "${fields[19]}"
}

# fw_resolv_nameservers <file>: the nameserver values of a resolv.conf, one
# per line (comments and other lines skipped). Prints nothing if the file is
# missing.
fw_resolv_nameservers() {
    local key value rest
    [ -r "$1" ] || return 0
    while read -r key value rest || [ -n "$key" ]; do
        [ "$key" = nameserver ] && [ -n "$value" ] && printf '%s\n' "$value"
    done <"$1"
    return 0
}

# fw_resolv_is_local <file>: true if the resolv.conf points to dnsmasq only
# (every nameserver is 127.0.0.1, at least one): the entrypoint already ran
# in this container (a second run within one start, or a shared network
# namespace whose resolv.conf the other container's start did not rewrite)
# and the original upstreams are in the saved copy.
fw_resolv_is_local() {
    local ns found=false
    while IFS= read -r ns; do
        [ "$ns" = 127.0.0.1 ] || return 1
        found=true
    done < <(fw_resolv_nameservers "$1")
    [ "$found" = true ]
}

# fw_resolv_upstreams <file>: the nameservers of a resolv.conf that dnsmasq
# can forward to, one per line, without duplicates: plain IPv4/IPv6 addresses
# (no zone index, no prefix), not dnsmasq itself or this container (see
# fw_self_address).
fw_resolv_upstreams() {
    local ns
    local -A seen=()
    while IFS= read -r ns; do
        case "$(fw_kind "$ns")" in ip4 | ip6) ;; *) continue ;; esac
        case "$ns" in */*) continue ;; esac
        fw_self_address "$ns" && continue
        [ -z "${seen[$ns]:-}" ] || continue
        seen[$ns]=1
        printf '%s\n' "$ns"
    done < <(fw_resolv_nameservers "$1")
}

# fw_render_resolv <file>: prints the resolv.conf that points to dnsmasq on
# 127.0.0.1, keeping the search, domain and options lines of <file>.
# Idempotent: rendering its own output gives the same text.
fw_render_resolv() {
    local line key
    printf '%s\n' '# Generated by the firewall devcontainer feature: dnsmasq filters DNS.' \
        'nameserver 127.0.0.1'
    [ -r "$1" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        read -r key _ <<<"$line"
        case "$key" in
            search | domain | options) printf '%s\n' "$line" ;;
        esac
    done <"$1"
}

# fw_log <message>: progress or note on stdout, prefixed like fw_err.
fw_log() {
    printf 'firewall: %s\n' "$*"
}

# fw_sudo_record_principals <record>: for a sudoers record (a logical line,
# continuations already joined) that weakens authentication, prints the
# principals it applies to, one per line: the user list of a rule with the
# NOPASSWD tag ("root, vscode ALL=(ALL) NOPASSWD: ALL"), the scope of
# "Defaults:<users> ... !authenticate", or ALL for an unscoped
# "Defaults ... !authenticate". Returns 1 for every other record (comments,
# blank lines, other rules).
fw_sudo_record_principals() {
    local rec="${1:-}" pre list p
    rec="${rec#"${rec%%[![:space:]]*}"}"
    case "$rec" in '#'[0-9]*) ;; '#'* | '') return 1 ;; esac
    case "$rec" in
        Defaults:*)
            case "$rec" in *'!authenticate'*) ;; *) return 1 ;; esac
            list="${rec#Defaults:}"
            list="$(printf '%s' "$list" | sed -E 's/[[:space:]]*,[[:space:]]*/,/g')"
            list="${list%%[[:space:]]*}"
            ;;
        Defaults | Defaults[[:space:]@!\>]*)
            case "$rec" in *'!authenticate'*) ;; *) return 1 ;; esac
            echo ALL
            return 0
            ;;
        *)
            case "$rec" in *NOPASSWD*=* | *=*NOPASSWD*) ;; *) return 1 ;; esac
            pre="${rec%%=*}"
            pre="$(printf '%s' "$pre" | sed -E 's/[[:space:]]*,[[:space:]]*/,/g')"
            list="${pre%%[[:space:]]*}"
            ;;
    esac
    local -a parts
    IFS=',' read -r -a parts <<<"$list"
    for p in "${parts[@]+"${parts[@]}"}"; do
        [ -n "$p" ] && printf '%s\n' "$p"
    done
    return 0
}

# fw_sudo_names <user>: the sudoers names that apply to <user>, one per line:
# the user, #uid, ALL, and %group / %#gid for each group.
fw_sudo_names() {
    local user="$1" g
    printf '%s\n' "$user" "#$(id -u "$user")" ALL
    for g in $(id -Gn "$user"); do printf '%%%s\n' "$g"; done
    for g in $(id -G "$user"); do printf '%%#%s\n' "$g"; done
}

# fw_sudo_flush: writes the record that fw_sudo_edit_file collected to its
# temp file, commented out if it applies to the user, and logs it. Works on
# the locals of fw_sudo_edit_file (bash's dynamic scoping): call it only from
# there.
fw_sudo_flush() {
    [ "$open" = true ] || return 0
    hit=false
    if principals="$(fw_sudo_record_principals "$rec")"; then
        mapfile -t plist <<<"$principals"
        for p in "${plist[@]}"; do
            for n in "${names[@]}"; do
                [ "$p" = "$n" ] && hit=true
            done
        done
    fi
    if [ "$hit" = true ]; then
        changed=true
        fw_log "lockSudo: disabled in $file for ${plist[*]}: ${rec}"
        while IFS= read -r line; do
            printf '# firewall (lockSudo): %s\n' "$line" >>"$tmp"
        done <<<"$lines"
    else
        printf '%s\n' "$lines" >>"$tmp"
    fi
    rec="" lines="" open=false
}

# fw_sudo_edit_file <file> <user>: comments out every record of the sudoers
# file that removes the password for <user> (see fw_sudo_record_principals),
# including continuation lines, and logs the affected principals. Best effort:
# aliases, netgroups and other includes are not understood; fw_lock_sudo
# verifies the result.
fw_sudo_edit_file() {
    local file="$1" user="$2" line rec="" lines="" open=false principals p hit n tmp changed=false
    local -a names=() plist=()
    mapfile -t names < <(fw_sudo_names "$user")
    tmp="$(mktemp)"
    while IFS= read -r line || [ -n "$line" ]; do
        if [ "$open" = false ]; then lines="$line"; else lines+=$'\n'"$line"; fi
        open=true
        case "$line" in
            *'\')
                rec+="${line%\\} "
                continue
                ;;
        esac
        rec+="$line"
        fw_sudo_flush
    done <"$file"
    fw_sudo_flush
    if [ "$changed" = true ]; then
        cat "$tmp" >"$file"
    fi
    rm -f "$tmp"
}

# fw_sudo_offenders: lists the sudoers files that still contain an active
# NOPASSWD or !authenticate, for error messages.
fw_sudo_offenders() {
    local out
    out="$(grep -lE '^[^#]*(NOPASSWD|!authenticate)' /etc/sudoers /etc/sudoers.d/* 2>/dev/null || true)"
    if [ -n "$out" ]; then
        printf '%s' "$out" | tr '\n' ' '
    else
        printf '(no file found by grep: an alias, netgroup or other include?)'
    fi
}

# fw_password_is_empty <passwd entry> <shadow entry>: true if the entries
# (getent passwd/shadow lines, the shadow one may be empty) give the user an
# empty password: an empty field (passwd -d) or the hash of an empty string.
# pam_unix accepts an empty field with "nullok" (the Debian and Ubuntu
# default) and the hash like any password, so sudo accepts both; sudo-rs
# refuses the empty field today. The shadow password counts only if the
# passwd one is "x". Locked hashes ("!...") and "*" values (no password, also
# what crypt returns on failure) never count. The hash check needs perl
# (perl-base, Essential on Debian and Ubuntu); without it, or if perl fails,
# it is skipped with a note. The hash goes to perl through the environment,
# not argv, so it does not show in ps.
fw_password_is_empty() {
    local pwent="${1:-}" shent="${2:-}" name pw sh hash rc=0
    [ -n "$pwent" ] || return 1
    IFS=: read -r name pw _ <<<"$pwent"
    [ -z "$pw" ] && return 0
    if [ "$pw" = x ]; then
        [ -n "$shent" ] || return 1
        IFS=: read -r _ sh _ <<<"$shent"
        [ -z "$sh" ] && return 0
        hash="$sh"
    else
        hash="$pw"
    fi
    case "$hash" in '!'* | '*'*) return 1 ;; esac
    if ! command -v perl >/dev/null 2>&1; then
        fw_log "lockSudo: perl not found, cannot check whether the password of '$name' is the hash of an empty string"
        return 1
    fi
    # PERL5OPT and PERL5LIB from the container env must not change the check.
    # shellcheck disable=SC2016 # perl code, not shell
    env -u PERL5OPT -u PERL5LIB FW_PWHASH="$hash" \
        perl -e 'my $h = $ENV{FW_PWHASH}; exit(crypt("", $h) eq $h ? 0 : 1)' || rc=$?
    case "$rc" in
        0) return 0 ;;
        1) return 1 ;;
    esac
    fw_log "lockSudo: perl failed (rc $rc), cannot check whether '$name' has the hash of an empty password"
    return 1
}

# fw_lock_sudo <user>: removes the passwordless sudo of <user> and verifies it.
# Edits /etc/sudoers.d/* (best effort), then checks the effective policy and
# exits via fw_err if <user> can still sudo without a password or has an
# empty password or the hash of one (fails rather than change the user's
# password). Idempotent; the container-start entrypoint calls it again.
# Without sudo installed or for root there is nothing to lock (returns 0 with
# a note).
fw_lock_sudo() {
    local user="${1:-}" file listing
    [ -n "$user" ] || fw_err "fw_lock_sudo: no user given"
    if [ "$user" = root ]; then
        fw_log "lockSudo: the remote user is root, nothing to lock (root can always change the firewall)"
        return 0
    fi
    id "$user" >/dev/null 2>&1 || fw_err "lockSudo is on but the remote user '$user' does not exist"
    if ! command -v sudo >/dev/null 2>&1; then
        fw_log "lockSudo: sudo is not installed, nothing to lock"
        return 0
    fi
    command -v runuser >/dev/null 2>&1 || fw_err "lockSudo: runuser (util-linux) not found, cannot verify"
    for file in /etc/sudoers.d/*; do
        # sudo skips names containing "." or ending in "~", so do we.
        case "${file##*/}" in *.* | *~) continue ;; esac
        [ -f "$file" ] || continue
        fw_sudo_edit_file "$file" "$user"
    done
    if command -v visudo >/dev/null 2>&1; then
        visudo -c >/dev/null || fw_err "visudo -c failed after removing passwordless sudo"
    fi
    if runuser -u "$user" -- sudo -n true </dev/null >/dev/null 2>&1; then
        fw_err "lockSudo: '$user' can still run sudo without a password; check: $(fw_sudo_offenders)"
    fi
    listing="$(sudo -n -l -U "$user" 2>&1 </dev/null || true)"
    case "$listing" in
        *NOPASSWD* | *'!authenticate'*)
            fw_err "lockSudo: the sudo policy of '$user' still has NOPASSWD or !authenticate; check: $(fw_sudo_offenders)"
            ;;
    esac
    if fw_password_is_empty "$(getent passwd "$user")" "$(getent shadow "$user" 2>/dev/null)"; then
        fw_err "lockSudo: '$user' has an empty password (or the hash of one), which sudo can accept; set or lock the password (for example passwd -l $user)"
    fi
    fw_log "lockSudo: '$user' has no passwordless sudo"
}
