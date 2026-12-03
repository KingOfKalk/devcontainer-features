#!/bin/sh
# postStartCommand of the firewall feature: waits until the entrypoint has
# loaded the firewall (ready marker), so the postStartCommands of later
# features and of devcontainer.json (e.g. starting an agent) run only behind
# the firewall. The devcontainer CLI does not wait for entrypoints. Fails if
# the firewall is not up after FW_READY_TIMEOUT seconds (default 30; the
# entrypoint failed closed, see the container log).
#
# Usage: wait-ready.sh [ready-file [pid1-stat-file]]
# The marker holds the start time of PID 1 (field 22 of /proc/1/stat, as
# fw_start_id in lib.sh writes it): /run survives a restart, so a marker of
# an earlier start must not count. The arguments override the paths for the
# tests; the feature's postStartCommand passes none. They are arguments, not
# environment variables, so no FW_* variable can redirect the ready or stat
# paths.
ready="${1:-/run/firewall.ready}"
stat="${2:-/proc/1/stat}"
timeout="${FW_READY_TIMEOUT:-30}"
set -f

# The timeout must be whole seconds, 0 (check once) to 99999 (so the test in
# the loop cannot overflow); anything else would make the loop endless.
case "$timeout" in
    [0-9] | [1-9][0-9] | [1-9][0-9][0-9] | [1-9][0-9][0-9][0-9] | [1-9][0-9][0-9][0-9][0-9]) ;;
    *)
        echo "(!) firewall: invalid FW_READY_TIMEOUT '$timeout', using 30" >&2
        timeout=30
        ;;
esac

# start_id: field 22 of the stat file, read after the last ")".
start_id() {
    line="$(cat "$stat" 2>/dev/null)" || return 1
    case "$line" in *')'*) ;; *) return 1 ;; esac
    # shellcheck disable=SC2086 # split the fields
    set -- ${line##*)}
    [ "$#" -ge 20 ] || return 1
    shift 19
    printf '%s\n' "$1"
}

want="$(start_id)"
i=0
while :; do
    if [ -n "$want" ] && [ -r "$ready" ] && [ "$(cat "$ready" 2>/dev/null)" = "$want" ]; then
        exit 0
    fi
    if [ "$i" -ge "$timeout" ]; then
        echo "(!) firewall: not ready after ${timeout}s, see the container log (docker logs)" >&2
        exit 1
    fi
    sleep 1
    i=$((i + 1))
done
