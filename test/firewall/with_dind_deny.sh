#!/usr/bin/env bash
# docker-in-docker in deny mode (egressPolicy and ingressPolicy deny, only
# Docker Hub allowed, so busybox can be pulled): nested containers resolve
# only allowed names, through dnsmasq, and reach only allowed IPs. Traffic
# within a Docker bridge and from this container to its nested containers
# (also published ports) stays open; from the bridges only DNS comes in.
# Runs as the remote user vscode (in the docker group).
set -e
# shellcheck source=/dev/null
source dev-container-features-test-lib
# shellcheck source=test/firewall/checks.sh
source ./checks.sh

net=firewall-test-net
srv=firewall-test-srv
srv0=firewall-test-srv0
pid=""
cleanup() {
    docker rm -f "$srv" "$srv0" >/dev/null 2>&1 || true
    docker network rm "$net" >/dev/null 2>&1 || true
    [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
}
trap cleanup EXIT

# hello <host> <port>: connects from this container and reads "hello".
hello() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2" && read -r l <&3 && [ "$l" = hello ]' _ "$1" "$2"; }
# http_hostname <host> <port> <name>: busybox httpd (serving /etc) answers
# with the hostname of container <name>.
http_hostname() {
    [ "$(curl -sS --max-time 5 "http://$1:$2/hostname")" = "$(docker inspect -f '{{.Config.Hostname}}' "$3")" ]
}
# nested_http <network> <url>: a busybox container on <network> fetches <url>.
nested_http() { nested --network "$1" busybox wget -q -T 5 -O /dev/null "$2"; }

check "running as the remote user" bash -c '[ "$(id -un)" = vscode ]'
check "firewall up" firewall_up
check "dockerd up" dockerd_up
# dockerd resolves through dnsmasq; the registry IPs land in egress_allow.
check "pull busybox (Docker Hub allowed)" pull_busybox
check "create a user-defined network" docker network create "$net"
check "start httpd on the user-defined network" \
    docker run -d --name "$srv" --network "$net" busybox httpd -f -p 8080 -h /etc
check "start httpd on the default bridge, published on 18080" \
    docker run -d --name "$srv0" -p 18080:8080 busybox httpd -f -p 8080 -h /etc
ip="$(docker inspect -f "{{(index .NetworkSettings.Networks \"$net\").IPAddress}}" "$srv")"
ip0="$(docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' "$srv0")"
gw0="$(docker network inspect -f '{{(index .IPAM.Config 0).Gateway}}' bridge)"
sleep 1

# DNS: only allowed names, whichever resolver a nested container asks.
check "default bridge: registry-1.docker.io resolves" nested_resolves bridge registry-1.docker.io
check "default bridge: github.com NXDOMAIN" nested_nxdomain bridge github.com
check "default bridge: another resolver (1.1.1.1) is redirected to dnsmasq" \
    nested_nxdomain bridge github.com 1.1.1.1
check "user-defined network: registry-1.docker.io resolves" nested_resolves "$net" registry-1.docker.io
check "user-defined network: github.com NXDOMAIN" nested_nxdomain "$net" github.com
check "user-defined network: another resolver (8.8.8.8) is redirected to dnsmasq" \
    nested_nxdomain "$net" github.com 8.8.8.8
# Egress of nested containers: the same rules as this container.
check "nested: TCP 443 to registry-1.docker.io (allowed)" nested_tcp bridge registry-1.docker.io 443
check "nested: no TCP to 1.1.1.1:443" no_nested_tcp bridge 1.1.1.1 443
# Local traffic: within a bridge, and this container to its nested ones.
check "user-defined network: container to container by name" nested_http "$net" "http://$srv:8080/hostname"
check "default bridge: container to container by IP" nested_http bridge "http://$ip0:8080/hostname"
check "this container to a nested container (user-defined network)" http_hostname "$ip" 8080 "$srv"
check "this container to a nested container (default bridge)" http_hostname "$ip0" 8080 "$srv0"
check "published port via localhost (docker-proxy)" http_hostname 127.0.0.1 18080 "$srv0"
check "published port via the bridge gateway" http_hostname "$gw0" 18080 "$srv0"
# Ingress: from the bridges only DNS reaches this container.
perl -MSocket=:all -e '
    socket(my $s, AF_INET, SOCK_STREAM, 0) or die "socket: $!";
    setsockopt($s, SOL_SOCKET, SO_REUSEADDR, 1);
    bind($s, pack_sockaddr_in(18090, INADDR_ANY)) or die "bind: $!";
    listen($s, 5) or die "listen: $!";
    while (accept(my $c, $s)) { print $c "hello\n"; close $c }' &
pid=$!
sleep 1
check "a server of this container on 0.0.0.0:18090 runs" hello 127.0.0.1 18090
check "ingress deny: nested container cannot reach it" no_nested_tcp bridge "$gw0" 18090

reportResults
