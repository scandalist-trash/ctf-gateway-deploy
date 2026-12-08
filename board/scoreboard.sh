#!/bin/sh
set -eu

ip link add wg0 type wireguard
ip address add 198.18.221.1/32 dev wg0
wg set wg0 listen-port 51820 private-key /keys/private.key \
    peer "$(cat /keys/peer.pub)" allowed-ips 198.18.221.2/32
ip link set wg0 up
ip route replace 198.18.221.2/32 dev wg0

exec python3 -m http.server 8080 --bind 198.18.221.1 --directory /opt/board/www
