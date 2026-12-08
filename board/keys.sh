#!/bin/sh
set -eu
umask 077

if [ -s /server/private.key ] && [ -s /server/peer.pub ] &&
   [ -s /client/private.key ] && [ -s /client/peer.pub ]; then
    exit 0
fi

wg genkey > /server/private.tmp
wg genkey > /client/private.tmp
wg pubkey < /client/private.tmp > /server/peer.tmp
wg pubkey < /server/private.tmp > /client/peer.tmp
for side in /server /client; do
    mv "$side/private.tmp" "$side/private.key"
    mv "$side/peer.tmp" "$side/peer.pub"
done
