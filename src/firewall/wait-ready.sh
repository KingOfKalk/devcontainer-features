#!/bin/sh
# postStartCommand of the firewall feature: waits until the entrypoint has
# loaded the firewall (ready marker), so the postStartCommands of later
# features and of devcontainer.json (e.g. starting an agent) run only behind
# the firewall. The devcontainer CLI does not wait for entrypoints. Fails if
# the firewall is not up after 30 s (the entrypoint failed closed, see the
# container log).
ready=/run/firewall.ready
i=0
while [ ! -e "$ready" ]; do
    if [ "$i" -ge 30 ]; then
        echo "(!) firewall: not ready after 30s, see the container log (docker logs)" >&2
        exit 1
    fi
    sleep 1
    i=$((i + 1))
done
exit 0
