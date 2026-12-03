#!/usr/bin/env bash
# Default lockSudo=true: the remote user (vscode) has no passwordless sudo.
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib

check "running as the remote user" bash -c '[ "$(id -un)" = vscode ]'
check "sudo -n is refused" bash -c '! sudo -n true'

reportResults
