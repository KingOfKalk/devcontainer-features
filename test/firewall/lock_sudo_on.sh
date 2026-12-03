#!/usr/bin/env bash
# Default lockSudo=true: the remote user (vscode) has no passwordless sudo,
# while sudo itself stays installed, and cannot stop dnsmasq.
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib
# shellcheck source=test/firewall/checks.sh
source ./checks.sh

check "running as the remote user" bash -c '[ "$(id -un)" = vscode ]'
check "sudo still installed" bash -c 'command -v sudo'
check "sudo -n is refused" bash -c '! sudo -n true'
check "sudo -n -l is refused" bash -c '! sudo -n -l'
check "dnsmasq running as dnsmasq" dnsmasq_running
check "the remote user cannot signal dnsmasq" dnsmasq_unkillable

reportResults
