#!/usr/bin/env bash
# Default options on a plain image (remote user root): the build-time install
# and the container start (entrypoint: ruleset, dnsmasq, resolv.conf, ready
# marker). Policies and lists are covered by the scenarios.
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib
# shellcheck source=test/firewall/checks.sh
source ./checks.sh

dir=/usr/local/share/firewall

# root-owned and not writable by group or others
secure() {
    local f="$1" owner perms
    [ -f "$f" ] || return 1
    owner="$(stat -c '%U' "$f")"
    perms="$(stat -c '%A' "$f")"
    [ "$owner" = root ] && [ "${perms:5:1}" = - ] && [ "${perms:8:1}" = - ]
}

# Applies the table in check mode (needs NET_ADMIN, which the feature adds).
# If the test environment gives no netlink access, fall back to the header
# and say so.
nft_valid() {
    local out
    if out="$(nft -c -f "$dir/firewall.nft" 2>&1)"; then
        return 0
    fi
    case "$out" in
        *"Operation not permitted"* | *"Permission denied"*)
            echo "nft -c not permitted here, checking the header only: $out" >&2
            grep -q '^table inet firewall' "$dir/firewall.nft"
            ;;
        *)
            echo "$out" >&2
            return 1
            ;;
    esac
}

check "lib.sh installed securely" secure "$dir/lib.sh"
check "feature.env installed securely" secure "$dir/feature.env"
check "firewall.nft installed securely" secure "$dir/firewall.nft"
check "share dir not writable by others" bash -c "[ \"\$(stat -c '%U' $dir)\" = root ] && [ \"\$(stat -c '%A' $dir | cut -c6,9)\" = '--' ]"
for key in FW_EGRESS_POLICY FW_EGRESS_ALLOW FW_EGRESS_DENY FW_INGRESS_POLICY \
    FW_INGRESS_ALLOW FW_INGRESS_DENY FW_LOCK_SUDO FW_REMOTE_USER FW_DNSMASQ_UID; do
    check "feature.env has $key" grep -q "^$key='" "$dir/feature.env"
done
check "default policies recorded" bash -c "grep -qx \"FW_EGRESS_POLICY='allow'\" $dir/feature.env && grep -qx \"FW_INGRESS_POLICY='allow'\" $dir/feature.env"
check "firewall.nft is valid" nft_valid
check "dnsmasq has nftset" bash -c 'dnsmasq --version | grep -qw nftset && ! dnsmasq --version | grep -q no-nftset'
check "dnsmasq user is not root" bash -c '[ "$(id -u dnsmasq)" -gt 0 ]'
check "dnsmasq uid matches feature.env" bash -c "grep -qx \"FW_DNSMASQ_UID='\$(id -u dnsmasq)'\" $dir/feature.env"
check "conntrack installed" bash -c 'command -v conntrack'
check "dnsmasq service not enabled" bash -c '! ls /etc/systemd/system/*.wants/dnsmasq* /etc/init.d/dnsmasq 2>/dev/null'

# Container start
check "entrypoint.sh installed securely" bash -c "[ -x $dir/entrypoint.sh ] && [ \"\$(stat -c %U:%a $dir/entrypoint.sh)\" = root:755 ]"
check "wait-ready.sh installed securely" bash -c "[ -x $dir/wait-ready.sh ] && [ \"\$(stat -c %U:%a $dir/wait-ready.sh)\" = root:755 ]"
check "firewall up" firewall_up
check "ruleset loaded" bash -c "nft list table inet firewall | grep -q \"chain egress_rules\""
check "dnsmasq running as dnsmasq" dnsmasq_running
check "upstream nameservers saved securely" secure "$dir/upstream-resolv.conf"
check "upstream nameservers recorded" grep -q "^nameserver " "$dir/upstream-resolv.conf"
check "github.com resolves" resolves github.com
check "TCP 443 to github.com" tcp github.com 443

reportResults
