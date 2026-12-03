#!/usr/bin/env bash
# Unit tests for the sudoers line matching and editing in src/firewall/lib.sh
# (the parts that need no root and no sudo).
set -u
cd "$(dirname "$0")" || exit 1
# shellcheck source=assert.sh
. ./assert.sh
# shellcheck source=../../../src/firewall/lib.sh
. ../../../src/firewall/lib.sh

pr() { fw_sudo_record_principals "$1" | tr '\n' ' '; }

# --- fw_sudo_record_principals ---
assert_eq 'vscode ' "$(pr 'vscode ALL=(root) NOPASSWD:ALL')" "plain rule"
assert_eq 'vscode ' "$(pr '   vscode	ALL=(ALL) NOPASSWD: ALL')" "leading blanks, tab"
assert_eq 'root vscode ' "$(pr 'root, vscode ALL=(ALL) NOPASSWD: ALL')" "user list with a space"
assert_eq 'root vscode ' "$(pr 'root ,vscode ALL=(ALL) NOPASSWD: ALL')" "space before the comma"
assert_eq 'root vscode ' "$(pr 'root,vscode ALL=(ALL) NOPASSWD: ALL')" "user list without space"
assert_eq '%sudo ' "$(pr '%sudo ALL=(ALL:ALL) NOPASSWD: ALL')" "group rule"
assert_eq '%#27 ' "$(pr '%#27 ALL=(ALL) NOPASSWD: ALL')" "gid rule"
assert_eq '#1000 ' "$(pr '#1000 ALL=(ALL) NOPASSWD: ALL')" "uid rule"
assert_eq 'ALL ' "$(pr 'ALL ALL=(ALL) NOPASSWD: ALL')" "ALL rule"
assert_eq 'vscode ' "$(pr 'vscode ALL=(ALL) ALL, NOPASSWD: /bin/true')" "NOPASSWD on a later command"
assert_eq 'vscode ' "$(pr 'Defaults:vscode !authenticate')" "Defaults !authenticate for a user"
assert_eq 'vscode alice ' "$(pr 'Defaults:vscode, alice !authenticate')" "Defaults !authenticate for two users"
assert_eq 'ALL ' "$(pr 'Defaults !authenticate')" "global Defaults !authenticate"
assert_fails "comment" fw_sudo_record_principals '# vscode ALL=(ALL) NOPASSWD: ALL'
assert_fails "blank" fw_sudo_record_principals '   '
assert_fails "rule with password" fw_sudo_record_principals 'vscode ALL=(ALL) ALL'
assert_fails "Defaults env_reset" fw_sudo_record_principals 'Defaults env_reset'
assert_fails "Defaults:user other option" fw_sudo_record_principals 'Defaults:vscode timestamp_timeout=5'
assert_fails "alias definition" fw_sudo_record_principals 'User_Alias ADMINS = vscode, alice'

# --- fw_sudo_edit_file on a temp file, for the current user ---
mk_tmp
me="$(id -un)"
f="$TMP/sudoers"
cat >"$f" <<EOT
# keep
Defaults env_reset

$me ALL=(root) NOPASSWD:ALL
other ALL=(ALL) NOPASSWD: ALL
root,\\
  $me ALL=(ALL) \\
  NOPASSWD: ALL
alice, $me ALL=(ALL) NOPASSWD: ALL
Defaults:$me !authenticate
%nogroupmatch ALL=(ALL) NOPASSWD: ALL
$me ALL=(ALL) ALL
EOT
out="$(fw_sudo_edit_file "$f" "$me")"
assert_contains "$out" "lockSudo: disabled in $f for $me" "log names the principal"
assert_contains "$out" "alice" "log names the other principal of a list"
assert_contains "$out" "root" "log names root of the continued list"
active="$(grep -v '^#' "$f" | grep -c NOPASSWD)"
assert_eq "2" "$active" "only the unrelated NOPASSWD rules remain"
assert_ok "other user kept" grep -q '^other ALL=(ALL) NOPASSWD: ALL' "$f"
assert_ok "unmatched group kept" grep -q '^%nogroupmatch ALL' "$f"
assert_ok "password rule kept" grep -q "^$me ALL=(ALL) ALL" "$f"
assert_ok "blank line and comment kept" grep -q '^# keep' "$f"
assert_fails "no active !authenticate" grep -q '^Defaults:.*!authenticate' "$f"
assert_eq "0" "$(grep -c '^  ' "$f")" "continuation lines are commented too"
# idempotent
before="$(cat "$f")"
out="$(fw_sudo_edit_file "$f" "$me")"
assert_eq "$before" "$(cat "$f")" "second run changes nothing"
assert_eq "" "$out" "second run logs nothing"

# --- fw_password_is_empty <passwd entry> <shadow entry> ---
pwent='u:x:1001:1001::/home/u:/bin/bash'
assert_ok "empty shadow password (passwd -d)" fw_password_is_empty "$pwent" 'u::20425:0:99999:7:::'
assert_ok "empty passwd password, no shadow" fw_password_is_empty 'u::1001:1001::/home/u:/bin/bash' ''
assert_fails "locked (useradd default)" fw_password_is_empty "$pwent" 'u:!:20425:0:99999:7:::'
assert_fails "locked hash (passwd -l)" fw_password_is_empty "$pwent" 'u:!$6$s$h:20425:0:99999:7:::'
assert_fails "no password (*)" fw_password_is_empty "$pwent" 'u:*:20425:0:99999:7:::'
assert_fails "password set" fw_password_is_empty "$pwent" 'u:$y$j9T$s$h:20425:0:99999:7:::'
assert_fails "x without a shadow entry" fw_password_is_empty "$pwent" ''
assert_fails "no passwd entry" fw_password_is_empty '' 'u::20425:0:99999:7:::'

# The hash of an empty string counts as empty (sudo accepts it). Hashes made
# here with perl's crypt, as the check itself uses it.
mkhash() { perl -e 'print crypt($ARGV[0], $ARGV[1])' "$1" "$2"; }
sh6="$(mkhash '' '$6$saltsalt$')"
shy="$(mkhash '' '$y$j9T$saltsalt$')"
sdes="$(mkhash '' 'ab')"
assert_contains "$sh6" '$6$saltsalt$' "sha512crypt hash generated"
assert_contains "$shy" '$y$j9T$saltsalt$' "yescrypt hash generated"
assert_eq 13 "${#sdes}" "DES hash generated"
assert_ok "hash of the empty string (\$6\$)" fw_password_is_empty "$pwent" "u:$sh6:20425:0:99999:7:::"
assert_ok "hash of the empty string (yescrypt \$y\$)" fw_password_is_empty "$pwent" "u:$shy:20425:0:99999:7:::"
assert_ok "hash of the empty string (DES)" fw_password_is_empty "$pwent" "u:$sdes:20425:0:99999:7:::"
assert_ok "hash of the empty string in the passwd field" fw_password_is_empty "u:$sh6:1001:1001::/home/u:/bin/bash" ''
assert_fails "hash of a non-empty password" fw_password_is_empty "$pwent" "u:$(mkhash secret '$6$saltsalt$'):20425:0:99999:7:::"
assert_fails "hash of a non-empty password (yescrypt)" fw_password_is_empty "$pwent" "u:$(mkhash secret '$y$j9T$saltsalt$'):20425:0:99999:7:::"
assert_fails "locked hash of the empty string (!\$6\$...)" fw_password_is_empty "$pwent" "u:!$sh6:20425:0:99999:7:::"
assert_fails "unknown hash scheme" fw_password_is_empty "$pwent" 'u:$9$x$y:20425:0:99999:7:::'
assert_fails "star-prefixed value (crypt's failure result)" fw_password_is_empty "$pwent" 'u:*0:20425:0:99999:7:::'
assert_fails "star-prefixed hash of the empty string" fw_password_is_empty "$pwent" "u:*$sh6:20425:0:99999:7:::"
# Without perl on PATH the hash check is skipped (not detected), with a note.
mkdir "$TMP/noperl"
no_perl() { local PATH="$TMP/noperl"; fw_password_is_empty "$@"; }
assert_fails "no perl: hash of the empty string not detected" no_perl "$pwent" "u:$sh6:20425:0:99999:7:::"
out="$(no_perl "$pwent" "u:$sh6:20425:0:99999:7:::" || true)"
assert_contains "$out" "lockSudo: perl not found, cannot check whether the password of 'u' is the hash of an empty string" "no perl: log note"
assert_ok "no perl: an empty field is still detected" no_perl "$pwent" 'u::20425:0:99999:7:::'
# fake_perl <rc> <entries...>: runs the check with a fake perl first on PATH
# that always exits with <rc>.
fake_perl() {
    local dir="$TMP/perl$1"
    mkdir -p "$dir"
    printf '#!/bin/sh\nexit %s\n' "$1" >"$dir/perl"
    chmod +x "$dir/perl"
    shift
    local PATH="$dir:$PATH"
    fw_password_is_empty "$@"
}
shsecret="$(mkhash secret '$6$saltsalt$')"
# A perl that always matches: the fake is used, and the "!" / "*" guard runs
# before perl.
assert_ok "fake perl 0: is used (any hash detected)" fake_perl 0 "$pwent" "u:$shsecret:20425:0:99999:7:::"
for v in "!$sh6" "*$sh6" '!!' '!' '*'; do
    assert_fails "fake perl 0: [$v] not detected (guard before perl)" fake_perl 0 "$pwent" "u:$v:20425:0:99999:7:::"
done
# perl failing (rc other than 0 or 1): not detected, with a note.
assert_fails "perl fails: not detected" fake_perl 2 "$pwent" "u:$sh6:20425:0:99999:7:::"
out="$(fake_perl 2 "$pwent" "u:$sh6:20425:0:99999:7:::" || true)"
assert_contains "$out" "lockSudo: perl failed (rc 2), cannot check whether 'u' has the hash of an empty password" "perl fails: log note"
assert_not_contains "$out" "$sh6" "perl fails: the hash is not logged"
# PERL5OPT and PERL5LIB from the environment do not break the check.
assert_ok "PERL5OPT/PERL5LIB ignored" env PERL5OPT=-MNoSuchModule PERL5LIB=/nonexistent \
    bash -c '. ../../../src/firewall/lib.sh; fw_password_is_empty "$1" "$2"' _ "$pwent" "u:$sh6:20425:0:99999:7:::"

assert_done
