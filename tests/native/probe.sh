#!/usr/bin/env bash
set -Eeuo pipefail

[[ $# = 1 ]] || { printf 'Usage: %s PLAYER_IP\n' "$0" >&2; exit 1; }
player_ip=$1
base=http://127.0.0.1:10090
config=/etc/ctf-gateway-native/squid.conf
webmin_config=/etc/ctf-gateway-native/webmin/miniserv.conf
webmin_password=/etc/ctf-gateway-native/webmin.password
webmin_root=/opt/ctf-gateway-native/webmin
service_user=ctf-gateway

work=$(mktemp -d)
webmin_pid=
squid_pid=
cleanup() {
    local pid
    for pid in "$webmin_pid" "$squid_pid"; do
        if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
    done
    wait 2>/dev/null || true
    rm -rf -- "$work"
}
trap cleanup EXIT

fail() { printf '%s\n' "$*" >&2; exit 1; }

install -d -o "$service_user" -g "$service_user" -m 0750 /run/ctf-squid-native /run/ctf-webmin-native
runuser -u "$service_user" -- /usr/sbin/squid-openssl -k parse -f "$config" >"$work/squid-parse.log" 2>&1 ||
    { cat "$work/squid-parse.log" >&2; fail 'Squid rejected its native configuration.'; }
umask 027
runuser -u "$service_user" -- /usr/sbin/squid-openssl -N -f "$config" >"$work/squid.log" 2>&1 &
squid_pid=$!
runuser -u "$service_user" -- perl "$webmin_root/miniserv.pl" --nofork "$webmin_config" >"$work/webmin.log" 2>&1 &
webmin_pid=$!

wait_webmin() {
    local time
    for time in {1..25}; do
        if curl --noproxy '*' -fsS --max-time 1 -o "$work/login.html" "$base/" 2>/dev/null; then return; fi
        if ! kill -0 "$webmin_pid" 2>/dev/null; then cat "$work/webmin.log" >&2; fail 'Webmin exited during startup.'; fi
        sleep .2
    done
    fail 'Webmin did not start.'
}
wait_webmin
if ! grep -qi 'session_login\.cgi' "$work/login.html"; then
    grep -i '<title' "$work/login.html" >&2 || true
    cat "$work/webmin.log" >&2
    fail 'Webmin did not serve its login form.'
fi
printf 'Webmin native service login form: HTTP 200\n'

probe_tls() {
    local response
    response=$(
    curl --noproxy '' --proxy "http://$player_ip:3139" --cacert /fixtures/viewer/inspect-ca.crt \
        --max-time 5 --silent --output /dev/null --write-out '%{http_code} %{http_connect}' \
        https://docs.ctf.test/guide/index.html || true
    )
    if [[ "$response" == '000 '* ]]; then
        printf '%s' "${response#* }"
    else
        printf '%s' "${response%% *}"
    fi
}
expect_tls() {
    local wanted=$1 got time
    for time in {1..20}; do
        got=$(probe_tls 2>/dev/null || true)
        if [[ "$got" == "$wanted" ]]; then printf 'Squid HTTPS response: %s\n' "$got"; return; fi
        if ! kill -0 "$squid_pid" 2>/dev/null; then cat "$work/squid.log" >&2; fail 'Squid exited during startup.'; fi
        sleep .15
    done
    cat "$work/squid.log" >&2
    fail "Expected HTTPS $wanted via Squid, observed $got."
}
expect_tls 200
if curl --noproxy '' --proxy "http://$player_ip:3139" --cacert /fixtures/proxy/origin-ca.crt \
    --max-time 5 --silent --output /dev/null https://docs.ctf.test/guide/index.html; then
    fail 'Connection unexpectedly trusted a wrong inspection CA.'
else
    [[ $? == 60 ]] || fail 'The wrong-CA probe did not fail certificate verification as intended.'
fi
printf 'HTTPS rejected with an unrelated client trust root\n'

(
    umask 077
    secret=$(cat "$webmin_password")
    printf '%s' "$secret" > "$work/password"
)
curl --noproxy '*' --silent --show-error --fail --max-time 5 \
    --cookie testing=1 --cookie-jar "$work/cookies" --referer "$base/" \
    --header "Origin: $base" --data-urlencode user=ctf-demo \
    --data-urlencode "pass@$work/password" --data-urlencode 'page=/squid/' \
    --output "$work/login-result.html" "$base/session_login.cgi"
rm -f -- "$work/password"
curl --noproxy '*' --silent --show-error --fail --max-time 5 \
    --cookie "$work/cookies" --referer "$base/squid/" \
    --output "$work/access.html" "$base/squid/edit_acl.cgi"
grep -q 'denied_hosts' "$work/access.html" || fail 'Native Webmin login did not reach the Squid ACL module.'
printf 'Webmin native authentication and Squid ACL page verified\n'

denied=$(sed -nE 's/^acl[[:space:]]+denied_hosts.*"([^"]+)"[[:space:]]*$/\1/p' "$config")
[[ -f "$denied" && "$denied" == /var/lib/ctf-gateway-native/* ]] || fail 'Cannot find the native Squid denylist.'
index=$(sed -nE 's@.*acl\.cgi\?index=([0-9]+)[^>]*>denied_hosts<.*@\1@p' "$work/access.html")
[[ "$index" =~ ^[0-9]+$ ]] || fail 'Cannot find the native Webmin denylist editor.'

save_denylist() {
    local entries=$1
    curl --noproxy '*' --silent --show-error --fail --max-time 5 \
        --cookie "$work/cookies" --referer "$base/squid/acl.cgi?index=$index" \
        --header "Origin: $base" --form-string "index=$index" --form-string name=denied_hosts \
        --form-string type=dstdomain --form-string nodns=1 --form-string "file=$denied" \
        --form-string "vals=$entries" --output "$work/save.html" "$base/squid/acl_save.cgi"
    if [[ $(cat "$denied") != "$entries" ]]; then
        cat /var/log/ctf-gateway-native/webmin/miniserv.error >&2
        fail 'Webmin did not save the requested denylist entries.'
    fi
}

apply_webmin() {
    curl --noproxy '*' --silent --show-error --fail --max-time 5 \
        --cookie "$work/cookies" --referer "$base/squid/edit_acl.cgi" \
        --output "$work/reload.html" "$base/squid/restart.cgi?redir=%2Fsquid%2Fedit%5Facl%2Ecgi"
}

original=$(cat "$denied")
save_denylist "$original"$'\n'docs.ctf.test
apply_webmin
expect_tls 403
save_denylist "$original"
apply_webmin
expect_tls 200
printf 'Native install smoke test passed.\n'
