#!/usr/bin/env bash
# firewall feature entrypoint, runs as root at every container start (also on
# restarts, so every step is idempotent). Loads the nftables ruleset, starts
# dnsmasq, points /etc/resolv.conf at it, flushes conntrack and writes the
# ready marker the feature's postStartCommand (wait-ready.sh) waits for.
#
# The devcontainer CLI runs this as one line of its PID-1 shell, without
# "set -e": our exit code is ignored. So failures are handled here (fail
# closed): print "(!) firewall: ...", load the lock-down ruleset (only
# loopback), and if even that fails, stop the container with "kill 1" (the
# PID-1 shell traps SIGTERM and exits). The ready marker is never written on
# failure, so wait-ready.sh times out and user postStartCommands don't run.
# Output goes to the container log.
set -uo pipefail

SHARE_DIR=/usr/local/share/firewall
READY=/run/firewall.ready
PIDFILE=/run/firewall-dnsmasq.pid
UPSTREAM_FILE="$SHARE_DIR/upstream-resolv.conf"
RESOLV=/etc/resolv.conf
ARGS=("$@")

# The container's /run may survive a restart: no marker until this start is
# done.
rm -f "$READY" 2>/dev/null

# stop_dnsmasq: stops the dnsmasq of the pid file (only if that PID really is
# dnsmasq) and removes the pid file.
stop_dnsmasq() {
    local old
    [ -r "$PIDFILE" ] || return 0
    old="$(cat "$PIDFILE" 2>/dev/null)"
    case "$old" in
        '' | *[!0-9]*) ;;
        *)
            if [ "$(cat "/proc/$old/comm" 2>/dev/null)" = dnsmasq ]; then
                kill "$old" 2>/dev/null
                for _ in 1 2 3 4 5 6 7 8 9 10; do
                    [ -d "/proc/$old" ] || break
                    sleep 0.2
                done
            fi
            ;;
    esac
    rm -f "$PIDFILE"
}

# fail_closed <reason>: never returns.
fail_closed() {
    printf '(!) firewall: %s\n' "$*" >&2
    rm -f "$READY" 2>/dev/null
    # A running dnsmasq (this or an earlier run) would keep forwarding queries.
    stop_dnsmasq
    if declare -F fw_render_lockdown >/dev/null && command -v nft >/dev/null 2>&1 &&
        fw_render_lockdown | nft -f -; then
        printf '(!) firewall: lock-down ruleset loaded, only loopback traffic passes; the container is not ready\n' >&2
        [ "${#ARGS[@]}" -eq 0 ] || exec "${ARGS[@]}"
        exit 1
    fi
    printf '(!) firewall: cannot load the lock-down ruleset either, stopping the container\n' >&2
    # As PID 1 (used as the image's ENTRYPOINT), exiting stops the container.
    [ "$$" -eq 1 ] || kill -TERM 1
    exit 1
}

# shellcheck source=src/firewall/lib.sh
. "$SHARE_DIR/lib.sh" 2>/dev/null || fail_closed "cannot read $SHARE_DIR/lib.sh"

[ "$(id -u)" = 0 ] ||
    fail_closed "the entrypoint must run as root, runs as '$(id -un)' (is containerUser set to a non-root user?)"
[ -r "$SHARE_DIR/feature.env" ] || fail_closed "missing $SHARE_DIR/feature.env"
[ -r "$SHARE_DIR/firewall.nft" ] || fail_closed "missing $SHARE_DIR/firewall.nft"
for tool in nft dnsmasq conntrack; do
    command -v "$tool" >/dev/null 2>&1 || fail_closed "$tool not found"
done

# shellcheck source=/dev/null
. "$SHARE_DIR/feature.env" || fail_closed "cannot read $SHARE_DIR/feature.env"
err="$( (fw_validate) 2>&1)" || fail_closed "invalid options in feature.env: ${err#'(!) firewall: '}"
user="${FW_REMOTE_USER:-root}"

# Features installed after this one, or anything run as root before the
# start, can add sudo grants again.
if [ "${FW_LOCK_SUDO:-}" = true ]; then
    ( fw_lock_sudo "$user" ) || fail_closed "lockSudo: cannot verify that '$user' has no passwordless sudo (a NOPASSWD rule, an empty password, or a failed check; see the line above)"
fi
if [ "$user" = root ]; then
    printf '(!) firewall: warning: the remote user is root and can change or switch off the firewall\n' >&2
elif id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
    printf "(!) firewall: warning: the remote user '%s' is in the docker group and can switch off the firewall (e.g. docker run --privileged --net=host)\n" "$user" >&2
fi

# Upstream nameservers: the container's original resolv.conf, saved whenever
# it comes from Docker. Docker writes a new resolv.conf on every container
# start, also after a change of the container's networks, so a start re-reads
# the upstreams. The saved copy is used only if the file already points to
# dnsmasq (127.0.0.1): on a second run of the entrypoint within one start, or
# with a shared network namespace (network_mode: service:<x>, --network
# container:<id>), where the file belongs to the other container and Docker
# leaves it alone when only this container restarts.
if ! fw_resolv_is_local "$RESOLV"; then
    fw_log "upstream nameservers from $RESOLV"
    mapfile -t found < <(fw_resolv_upstreams "$RESOLV")
    [ "${#found[@]}" -gt 0 ] || fail_closed "no usable upstream nameserver in $RESOLV"
    if ! {
        printf '%s\n' '# Original nameservers of this container, saved by the firewall feature.'
        printf 'nameserver %s\n' "${found[@]}"
    } >"$UPSTREAM_FILE.tmp" || ! chmod 0644 "$UPSTREAM_FILE.tmp" ||
        ! mv -f "$UPSTREAM_FILE.tmp" "$UPSTREAM_FILE"; then
        fail_closed "cannot save the upstream nameservers to $UPSTREAM_FILE"
    fi
else
    fw_log "$RESOLV already points to dnsmasq (second run or shared network namespace): using the upstream nameservers saved in $UPSTREAM_FILE"
fi
mapfile -t upstreams < <(fw_resolv_upstreams "$UPSTREAM_FILE")
[ "${#upstreams[@]}" -gt 0 ] ||
    fail_closed "no usable upstream nameserver: $RESOLV points to 127.0.0.1 and $UPSTREAM_FILE has none"

conf="$( (fw_render_dnsmasq "${upstreams[@]}") 2>&1)" ||
    fail_closed "cannot render the dnsmasq config: ${conf#'(!) firewall: '}"
if ! printf '%s\n' "$conf" >"$SHARE_DIR/dnsmasq.conf" || ! chmod 0644 "$SHARE_DIR/dnsmasq.conf"; then
    fail_closed "cannot write $SHARE_DIR/dnsmasq.conf"
fi

# dnsmasq fills the sets only from upstream replies, so after loading the
# ruleset (empty sets) it must start fresh, not answer from its cache.
stop_dnsmasq

# The ruleset and dnsmasq's upstreams (sets dns_upstream4/6) in one
# transaction.
elements="$( (fw_render_upstream_elements "${upstreams[@]}") 2>&1)" ||
    fail_closed "cannot render the upstream set: ${elements#'(!) firewall: '}"
err="$({ cat "$SHARE_DIR/firewall.nft" && printf '%s\n' "$elements"; } | nft -f - 2>&1)" ||
    fail_closed "cannot load the nftables ruleset: $err"

err="$(dnsmasq --conf-file="$SHARE_DIR/dnsmasq.conf" --pid-file="$PIDFILE" 2>&1)" ||
    fail_closed "cannot start dnsmasq: $err"
pid="$(cat "$PIDFILE" 2>/dev/null)"
if [ -z "$pid" ] || [ "$(cat "/proc/$pid/comm" 2>/dev/null)" != dnsmasq ]; then
    fail_closed "dnsmasq is not running after its start"
fi

# Docker bind-mounts /etc/resolv.conf: rewrite it in place, never replace it.
resolv="$(fw_render_resolv "$RESOLV")" || fail_closed "cannot read $RESOLV"
printf '%s\n' "$resolv" >"$RESOLV" || fail_closed "cannot write $RESOLV"

# Connections opened before the ruleset was loaded would pass as
# "established": drop them.
err="$(conntrack -F 2>&1)" || fail_closed "cannot flush conntrack: $err"

# The marker holds the start time of PID 1, so wait-ready.sh never accepts a
# marker of an earlier start (/run may survive a restart).
start_id="$(fw_start_id /proc/1/stat)" || fail_closed "cannot read the start time of PID 1"
if ! printf '%s\n' "$start_id" >"$READY" || ! chmod 0644 "$READY"; then
    fail_closed "cannot write the ready marker $READY"
fi
fw_log "ready (egress ${FW_EGRESS_POLICY}, ingress ${FW_INGRESS_POLICY}, upstream ${upstreams[*]})"

[ "${#ARGS[@]}" -eq 0 ] || exec "${ARGS[@]}"
exit 0
