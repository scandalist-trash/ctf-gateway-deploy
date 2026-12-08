#!/bin/sh
set -eu

origin=https://docs.ctf.test

through_proxy() {
    curl --disable --silent --show-error --connect-timeout 4 --max-time 10 \
        --proxy http://squid:3128 --noproxy '' "$@"
}

trusted_proxy() {
    through_proxy --cacert /pki/inspect-ca.crt "$@"
}

expect() {
    if [ "$2" != "$3" ]; then
        printf 'FAIL %s: expected %s, got %s\n' "$1" "$2" "$3" >&2
        exit 1
    fi
    printf 'PASS %s (%s)\n' "$1" "$3"
}

body=$(trusted_proxy --fail "$origin/guide/index.html")
expect 'approved HTTPS page' 'CTF DOCS: public demo guide' "$body"
code=$(trusted_proxy --output /dev/null --write-out '%{http_code}' "$origin/guide/private.html")
expect 'explicitly denied path on the same host' 403 "$code"
code=$(trusted_proxy --output /dev/null --write-out '%{http_code}' "$origin/guide/other.html")
expect 'unlisted path' 403 "$code"

code=$(trusted_proxy --output /dev/null --write-out '%{http_code}' \
    --header 'Host: blocked.ctf.test' "$origin/guide/index.html")
expect 'unlisted host in an inspected HTTPS request' 403 "$code"
code=$(through_proxy --output /dev/null --write-out '%{http_code}' \
    http://docs.ctf.test:443/guide/index.html)
expect 'plaintext request to the approved address' 403 "$code"

status=0
through_proxy --output /dev/null "$origin/guide/index.html" 2>/dev/null || status=$?
expect 'proxy certificate absent from client trust' 60 "$status"

status=0
curl --disable --silent --proxy '' --noproxy '*' --connect-timeout 4 --max-time 10 \
    --output /dev/null "$origin/guide/index.html" || status=$?
expect 'origin DNS unavailable from the client network' 6 "$status"

if [ "${CTF_TEST_ORIGIN_IP:-}" ]; then
    status=0
    connect_time=$(curl --disable --silent --proxy '' --noproxy '*' \
        --connect-timeout 4 --max-time 10 --output /dev/null --write-out '%{time_connect}' \
        --resolve "docs.ctf.test:443:$CTF_TEST_ORIGIN_IP" "$origin/guide/index.html") || status=$?
    case "$status" in
        7|28) expect 'direct TCP connection to the origin IP never established' 0.000000 "$connect_time" ;;
        *) printf 'FAIL direct TCP connection: unexpected curl exit %s\n' "$status" >&2; exit 1 ;;
    esac
fi
