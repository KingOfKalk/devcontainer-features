#!/usr/bin/env bash
# The feature's postStartCommand (wait-ready.sh) runs before the user's: the
# user postStartCommand of this scenario found the ready marker and the
# firewall active (example.com denied). Runs as the remote user vscode.
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib
# shellcheck source=test/firewall/checks.sh
source ./checks.sh

check "user postStartCommand ran" test -f /tmp/firewall-start-gate
check "it ran after the ready marker, behind the firewall" \
    bash -c 'cat /tmp/firewall-start-gate; [ "$(cat /tmp/firewall-start-gate)" = "ready blocked" ]'
check "firewall up" firewall_up
check "remote user cannot write the marker" bash -c '! touch /run/firewall.ready 2>/dev/null'
check "wait-ready.sh returns at once when ready" timeout 5 /usr/local/share/firewall/wait-ready.sh

reportResults
