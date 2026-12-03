#!/usr/bin/env bash
# Default lockSudo=true: the remote user (vscode) has no passwordless sudo,
# while sudo itself and the user's group membership stay untouched.
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib

check "running as the remote user" bash -c '[ "$(id -un)" = vscode ]'
check "sudo still installed" bash -c 'command -v sudo'
check "user still in group sudo" bash -c 'id -nG | tr " " "\n" | grep -qx sudo'
check "sudo -n is refused" bash -c '! sudo -n true'
check "sudo -n -l is refused" bash -c '! sudo -n -l'

reportResults
