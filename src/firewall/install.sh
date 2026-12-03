#!/usr/bin/env bash
# Installs the firewall feature at build time (root): nftables, dnsmasq (binary
# only, no service), conntrack, the validated options as feature.env, the
# rendered nftables ruleset, and, with lockSudo, removes the passwordless sudo
# of the remote user. The ruleset is loaded at container start.
set -euo pipefail

FEATURE_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=src/firewall/lib.sh
. "$FEATURE_DIR/lib.sh"

SHARE_DIR=/usr/local/share/firewall

fw_log() { printf 'firewall: %s\n' "$*"; }

shell_quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# lock_sudo <user>: comments out every sudoers.d line that grants <user>, a
# group of <user>, or ALL the NOPASSWD tag, then validates with visudo.
lock_sudo() {
    local user="$1" file line first principal principals changed new
    local -a names=("$user" ALL)
    local group
    for group in $(id -Gn "$user"); do
        names+=("%$group")
    done
    shopt -s nullglob
    for file in /etc/sudoers.d/*; do
        # sudo skips names containing "." or ending in "~", so do we.
        case "${file##*/}" in *.* | *~) continue ;; esac
        [ -f "$file" ] || continue
        new="$(mktemp)"
        changed=false
        while IFS= read -r line || [ -n "$line" ]; do
            first="${line#"${line%%[![:space:]]*}"}"
            case "$first" in
                '#'* | '') ;;
                *NOPASSWD*)
                    first="${first%%[[:space:]]*}"
                    IFS=',' read -r -a principals <<<"$first"
                    for principal in "${principals[@]}"; do
                        case " ${names[*]} " in
                            *" $principal "*)
                                line="# firewall (lockSudo): $line"
                                changed=true
                                break
                                ;;
                        esac
                    done
                    ;;
            esac
            printf '%s\n' "$line" >>"$new"
        done <"$file"
        if [ "$changed" = true ]; then
            cat "$new" >"$file"
            fw_log "lockSudo: removed NOPASSWD entries for $user from $file"
        fi
        rm -f "$new"
    done
    shopt -u nullglob
    if command -v visudo >/dev/null 2>&1; then
        visudo -c >/dev/null || fw_err "visudo -c failed after removing passwordless sudo"
    fi
    if grep -qs 'NOPASSWD' /etc/sudoers; then
        fw_log "note: /etc/sudoers itself contains NOPASSWD; check that it does not apply to $user"
    fi
}

if [ "$(id -u)" != "0" ]; then
    fw_err "install.sh must run as root"
fi

fw_load_options
fw_validate

if ! command -v apt-get >/dev/null 2>&1; then
    fw_err "only Debian/Ubuntu based images are supported (apt-get not found)"
fi
# shellcheck disable=SC1091
distro="$(. /etc/os-release 2>/dev/null && echo "${ID:-unknown}")"
case "$distro" in
    debian | ubuntu) ;;
    *) fw_err "only Debian and Ubuntu are supported, found '$distro'" ;;
esac
case "$(uname -m)" in
    x86_64 | aarch64 | arm64) ;;
    *) fw_err "only x86_64 and aarch64 are supported, found '$(uname -m)'" ;;
esac

# dnsmasq-base ships the binary without a service or init script, so nothing
# starts at boot; the entrypoint starts dnsmasq itself.
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y --no-install-recommends nftables dnsmasq-base conntrack
rm -rf /var/lib/apt/lists/*

if ! command -v dnsmasq >/dev/null 2>&1; then
    fw_err "dnsmasq binary not found after installing dnsmasq-base"
fi
dnsmasq_version="$(dnsmasq --version)"
case "$dnsmasq_version" in
    *no-nftset*) fw_err "this dnsmasq build has no nftset support" ;;
    *nftset*) ;;
    *) fw_err "this dnsmasq build has no nftset support" ;;
esac

# dnsmasq-base normally creates the "dnsmasq" system user; create it if not.
if ! id -u dnsmasq >/dev/null 2>&1; then
    fw_log "dnsmasq-base did not create the dnsmasq user; creating it"
    if command -v adduser >/dev/null 2>&1; then
        adduser --system --no-create-home --group --quiet dnsmasq
    else
        useradd --system --no-create-home --user-group --shell /usr/sbin/nologin dnsmasq
    fi
fi
FW_DNSMASQ_UID="$(id -u dnsmasq 2>/dev/null || true)"
case "$FW_DNSMASQ_UID" in
    '' | *[!0-9]* | 0) fw_err "the dnsmasq user is missing or has an invalid uid ('$FW_DNSMASQ_UID')" ;;
esac

FW_REMOTE_USER="${_REMOTE_USER:-root}"

install -d -m 0755 -o root -g root "$SHARE_DIR"
install -m 0644 -o root -g root "$FEATURE_DIR/lib.sh" "$SHARE_DIR/lib.sh"

{
    printf 'FW_EGRESS_POLICY=%s\n' "$(shell_quote "$FW_EGRESS_POLICY")"
    printf 'FW_EGRESS_ALLOW=%s\n' "$(shell_quote "$FW_EGRESS_ALLOW")"
    printf 'FW_EGRESS_DENY=%s\n' "$(shell_quote "$FW_EGRESS_DENY")"
    printf 'FW_INGRESS_POLICY=%s\n' "$(shell_quote "$FW_INGRESS_POLICY")"
    printf 'FW_INGRESS_ALLOW=%s\n' "$(shell_quote "$FW_INGRESS_ALLOW")"
    printf 'FW_INGRESS_DENY=%s\n' "$(shell_quote "$FW_INGRESS_DENY")"
    printf 'FW_LOCK_SUDO=%s\n' "$(shell_quote "$FW_LOCK_SUDO")"
    printf 'FW_REMOTE_USER=%s\n' "$(shell_quote "$FW_REMOTE_USER")"
    printf 'FW_DNSMASQ_UID=%s\n' "$(shell_quote "$FW_DNSMASQ_UID")"
} >"$SHARE_DIR/feature.env.tmp"
install -m 0644 -o root -g root "$SHARE_DIR/feature.env.tmp" "$SHARE_DIR/feature.env"
rm -f "$SHARE_DIR/feature.env.tmp"

nft_tmp="$(mktemp)"
trap 'rm -f "$nft_tmp"' EXIT
fw_render_nft >"$nft_tmp"
install -m 0644 -o root -g root "$nft_tmp" "$SHARE_DIR/firewall.nft"

if [ "$FW_LOCK_SUDO" = true ]; then
    if [ "$FW_REMOTE_USER" = root ]; then
        fw_log "lockSudo: the remote user is root, nothing to lock (root can always change the firewall)"
    elif ! id "$FW_REMOTE_USER" >/dev/null 2>&1; then
        fw_log "lockSudo: remote user '$FW_REMOTE_USER' does not exist, skipping"
    else
        lock_sudo "$FW_REMOTE_USER"
    fi
fi

fw_log "installed (dnsmasq uid $FW_DNSMASQ_UID)"
