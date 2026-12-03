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
check "marker holds the start time of PID 1" \
    bash -c '[ "$(cat /run/firewall.ready)" = "$(cut -d")" -f2- /proc/1/stat | cut -d" " -f21)" ]'
check "a marker of another start is not accepted" \
    bash -c 'echo 1 >/tmp/stale; ! FW_READY=/tmp/stale FW_READY_TIMEOUT=1 /usr/local/share/firewall/wait-ready.sh'
check "wait-ready.sh returns at once when ready" timeout 5 /usr/local/share/firewall/wait-ready.sh

reportResults
