#!/usr/bin/env bash
# lockSudo=false: passwordless sudo of the remote user stays.
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib

check "running as the remote user" bash -c '[ "$(id -un)" = vscode ]'
check "sudo -n works" sudo -n true

reportResults
