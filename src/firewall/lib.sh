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
