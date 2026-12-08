#!/bin/sh
set -eu

result_root=/results
printf '%s\n' '{"status":"running"}' > "$result_root/.board.json"
mv "$result_root/.board.json" "$result_root/board.json"

if ! ip link add wg0 type wireguard ||
   ! ip address add 198.18.221.2/32 dev wg0 ||
   ! wg set wg0 private-key /keys/private.key \
       peer "$(cat /keys/peer.pub)" allowed-ips 198.18.221.1/32 endpoint board:51820 ||
   ! ip link set wg0 up ||
   ! ip route replace 198.18.221.1/32 dev wg0; then
    printf '%s\n' '{"status":"error","message":"WireGuard failed to start inside the container"}' > "$result_root/.board.json"
    mv "$result_root/.board.json" "$result_root/board.json"
    exit 1
fi

exec python3 /opt/board/check.py
