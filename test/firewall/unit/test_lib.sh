#!/usr/bin/env bash
# Unit tests for option parsing and validation in src/firewall/lib.sh.
# shellcheck disable=SC2034 # FW_* variables are read by the sourced lib.sh
set -u
cd "$(dirname "$0")" || exit 1
# shellcheck source=assert.sh
. ./assert.sh
# shellcheck source=../../../src/firewall/lib.sh
. ../../../src/firewall/lib.sh

# --- fw_kind / fw_prefix: valid entries ---
check_entry() {
    # check_entry <entry> <kind> <prefix>
    assert_eq "$2" "$(fw_kind "$1")" "fw_kind $1"
    assert_eq "$3" "$(fw_prefix "$1")" "fw_prefix $1"
}
check_entry 10.0.0.0/8 ip4 8
check_entry 1.2.3.4 ip4 32
check_entry 0.0.0.0/0 ip4 0
check_entry 255.255.255.255 ip4 32
check_entry 2001:db8::/32 ip6 32
check_entry ::1 ip6 128
check_entry :: ip6 128
check_entry ::/0 ip6 0
check_entry 1:2:3:4:5:6:7:8 ip6 128
check_entry fe80::1 ip6 128
check_entry npmjs.org domain 32
check_entry registry.npmjs.org domain 32
check_entry localhost domain 32
check_entry a-b.example.com domain 32
check_entry Example.COM domain 32

# --- fw_kind: invalid entries ---
for bad in 300.1.1.1 1.2.3.256 1.2.3 1.2.3.4.5 10.0.0.0/33 10.0.0.0/ 10.0.0.0/x \
    2001:db8::/129 1::2::3 1:2:3:4:5:6:7:8:9 1:2:3:4:5:6:7 12345::1 :1 1: ::g ::1/ \
    foo_bar -x.com x-.com a.-x.com a.x-.com '*.example.com' '*' example..com \
    1.2.3.04 01.2.3.4 1.2.3.4/032 10.0.0.0/08 2001:db8::/064 ::1/00 \
    .example.com example.com. "$(printf 'a%.0s' $(seq 1 64)).com" a/24 ''; do
    assert_fails "fw_kind rejects [$bad]" fw_kind "$bad"
done
assert_ok "fw_kind accepts a 63 char label" fw_kind "$(printf 'a%.0s' $(seq 1 63)).com"
assert_fails "fw_kind rejects embedded newline" fw_kind $'a.com\nb.com'
assert_fails "fw_kind rejects embedded space" fw_kind "a.com b.com"
assert_fails "fw_kind rejects embedded tab" fw_kind $'a.com\tb.com'
assert_fails "fw_kind rejects trailing newline" fw_kind $'a.com\n'
assert_eq ip4 "$(fw_kind 0.0.0.0/0)" "fw_kind keeps 0 octet and prefix valid"

# --- fw_split ---
assert_eq $'a.com\nb.com' "$(fw_split " a.com , ,b.com ")" "fw_split trims and skips empty"
assert_eq "" "$(fw_split "")" "fw_split of empty list"
assert_eq "" "$(fw_split " , ,")" "fw_split of blanks"
assert_eq "1.2.3.4" "$(fw_split "1.2.3.4")" "fw_split single entry"
assert_eq $'a.com\nb.com\nc.com' "$(fw_split $'a.com\nb.com,c.com')" "fw_split treats newlines as separators"
assert_eq $'a.com\nb.com' "$(fw_split $' a.com \n\n b.com \n')" "fw_split trims lines and skips blank lines"
assert_eq $'a.com\nb.com' "$(fw_split $'a.com\r\nb.com\r\n')" "fw_split handles CRLF"

# --- fw_err ---
# fw_err and fw_validate exit; run them in a subshell so the test survives.
sub_err() ( fw_err "$@" )
sub_validate() ( fw_validate )
err="$( (fw_err "boom") 2>&1 >/dev/null)"
assert_eq "(!) firewall: boom" "$err" "fw_err message format"
assert_fails "fw_err exits non-zero" sub_err boom

# --- fw_validate ---
fw_reset() {
    FW_EGRESS_POLICY=allow
    FW_INGRESS_POLICY=allow
    FW_EGRESS_ALLOW=""
    FW_EGRESS_DENY=""
    FW_INGRESS_ALLOW=""
    FW_INGRESS_DENY=""
    FW_LOCK_SUDO=true
}
fw_reset
assert_ok "fw_validate accepts defaults" sub_validate
FW_EGRESS_POLICY=deny
FW_EGRESS_ALLOW="npmjs.org, 10.0.0.0/8 ,2001:db8::/32"
FW_EGRESS_DENY="evil.example"
FW_INGRESS_POLICY=deny
FW_INGRESS_ALLOW="192.168.0.0/16"
FW_INGRESS_DENY="::1"
assert_ok "fw_validate accepts a full config" sub_validate

fw_reset
FW_EGRESS_POLICY=block
assert_fails "fw_validate rejects bad egress policy" sub_validate
fw_reset
FW_INGRESS_POLICY=""
assert_fails "fw_validate rejects empty ingress policy" sub_validate
fw_reset
FW_EGRESS_ALLOW="ok.com,300.1.1.1"
assert_fails "fw_validate rejects bad egress allow entry" sub_validate
fw_reset
FW_EGRESS_DENY="*.example.com"
assert_fails "fw_validate rejects wildcard in egress deny" sub_validate
fw_reset
FW_INGRESS_ALLOW="example.com"
assert_fails "fw_validate rejects domain in ingress allow" sub_validate
fw_reset
FW_INGRESS_DENY="example.com"
assert_fails "fw_validate rejects domain in ingress deny" sub_validate
fw_reset
FW_EGRESS_DENY=$'ok.com\nbad_entry'
assert_fails "fw_validate checks every line of a multi-line list" sub_validate
fw_reset
FW_EGRESS_DENY=$'ok.com\n300.1.1.1'
assert_fails "fw_validate rejects bad entry on a later line" sub_validate
fw_reset
FW_EGRESS_ALLOW="a.com b.com"
assert_fails "fw_validate rejects whitespace inside an entry" sub_validate
fw_reset
FW_LOCK_SUDO=false
assert_ok "fw_validate accepts lockSudo false" sub_validate
for bad in yes 1 True "" ; do
    FW_LOCK_SUDO="$bad"
    assert_fails "fw_validate rejects lockSudo [$bad]" sub_validate
done
fw_reset
unset FW_LOCK_SUDO
assert_fails "fw_validate rejects unset lockSudo" sub_validate
fw_reset
FW_LOCK_SUDO=maybe
out="$( (fw_validate) 2>&1 || true)"
assert_contains "$out" "FW_LOCK_SUDO must be" "lockSudo error message"
fw_reset
FW_INGRESS_DENY="example.com"
out="$( (fw_validate) 2>&1 || true)"
assert_contains "$out" "ingress lists accept only IPs and CIDRs: example.com" "ingress domain message"
fw_reset
FW_EGRESS_POLICY=block
out="$( (fw_validate) 2>&1 || true)"
assert_contains "$out" "(!) firewall:" "policy error uses fw_err format"

# --- fw_load_options ---
unset EGRESSPOLICY EGRESSALLOW EGRESSDENY INGRESSPOLICY INGRESSALLOW INGRESSDENY LOCKSUDO
fw_load_options
assert_eq allow "$FW_EGRESS_POLICY" "default egress policy"
assert_eq "" "$FW_EGRESS_ALLOW" "default egress allow"
assert_eq "" "$FW_EGRESS_DENY" "default egress deny"
assert_eq allow "$FW_INGRESS_POLICY" "default ingress policy"
assert_eq "" "$FW_INGRESS_ALLOW" "default ingress allow"
assert_eq "" "$FW_INGRESS_DENY" "default ingress deny"
assert_eq true "$FW_LOCK_SUDO" "default lockSudo"
assert_ok "defaults pass fw_validate" sub_validate
EGRESSPOLICY=deny
EGRESSALLOW="npmjs.org"
EGRESSDENY="evil.example"
INGRESSPOLICY=deny
INGRESSALLOW="10.0.0.0/8"
INGRESSDENY="::1"
LOCKSUDO=false
fw_load_options
assert_eq deny "$FW_EGRESS_POLICY" "mapped egress policy"
assert_eq npmjs.org "$FW_EGRESS_ALLOW" "mapped egress allow"
assert_eq evil.example "$FW_EGRESS_DENY" "mapped egress deny"
assert_eq deny "$FW_INGRESS_POLICY" "mapped ingress policy"
assert_eq 10.0.0.0/8 "$FW_INGRESS_ALLOW" "mapped ingress allow"
assert_eq ::1 "$FW_INGRESS_DENY" "mapped ingress deny"
assert_eq false "$FW_LOCK_SUDO" "mapped lockSudo"
assert_ok "mapped options pass fw_validate" sub_validate

assert_done
