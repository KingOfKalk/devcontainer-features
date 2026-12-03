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
        '# Egress IP/CIDR entries (most specific first), then the IPs of allowed' \
        '# domains. Shared by output and forward (docker-in-docker containers).' \
        'chain egress_rules {'
    while IFS= read -r rule; do
        fw_rules "$rule"
    done < <(fw_ip_rules daddr "${FW_EGRESS_ALLOW:-}" "${FW_EGRESS_DENY:-}")
    fw_rules 'ip daddr @egress_allow4 accept' 'ip6 daddr @egress_allow6 accept'
    fw_block '}' '' \
        '# Priority -110: after conntrack (-200), before the DNAT (-100) of' \
        "# Docker's embedded DNS server 127.0.0.11, so the rules see the" \
        '# destination the process asked for. Only dnsmasq resolves; other' \
        '# resolvers are dropped, also on lo:' \
        '# - 127.0.0.11 (Docker, fixed address) also listens on random ports, the' \
        '#   DNAT targets, so only dnsmasq may reach that address at all.' \
        '# - Port 53 out: dnsmasq (its upstream queries) and root. Root because' \
        "#   dockerd's embedded resolver forwards external queries from inside" \
        "#   the container's network namespace as uid 0 when the host's resolver" \
        '#   is not on host loopback. A root remote user is no hard boundary anyway.' \
        '# - Queries to dnsmasq on 127.0.0.1.' \
        'chain output {'
    fw_rules "type filter hook output priority -110; policy $(fw_policy "${FW_EGRESS_POLICY:-}");" \
        "$established" \
        "$nd" \
        "$mld" \
        "ip daddr 127.0.0.11 meta skuid != $uid drop" \
        "meta l4proto { tcp, udp } th dport 53 meta skuid { 0, $uid } accept" \
        'ip daddr 127.0.0.1 meta l4proto { tcp, udp } th dport 53 accept' \
        "$dns_drop" \
        'oif "lo" accept' \
        'jump egress_rules'
    fw_block '}' '' 'chain forward {'
    fw_rules "type filter hook forward priority 0; policy $(fw_policy "${FW_EGRESS_POLICY:-}");" \
        "$established" \
        "$dns_drop" \
        'jump egress_rules'
    fw_block '}' '' 'chain input {'
    fw_rules "type filter hook input priority 0; policy $(fw_policy "${FW_INGRESS_POLICY:-}");" \
        'iif "lo" accept' \
        "$established" \
        "$nd" \
        "$mld"
    while IFS= read -r rule; do
        fw_rules "$rule"
    done < <(fw_ip_rules saddr "${FW_INGRESS_ALLOW:-}" "${FW_INGRESS_DENY:-}")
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
        no-resolv listen-address=127.0.0.1 bind-interfaces user=dnsmasq \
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
