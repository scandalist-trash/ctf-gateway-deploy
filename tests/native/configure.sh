#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# != 3 ]]; then
    printf 'Usage: %s PLAYER_IP PLAYER_CIDR ORIGIN_IP\n' "$0" >&2
    exit 1
fi

printf 'Native installer test on Debian %s\n' "$(cat /etc/debian_version)"
if command -v docker >/dev/null; then
    printf 'Unexpected Docker client inside the test container.\n' >&2
    exit 1
fi

mkdir -p /tmp/ctf-native/infra
cp -a /source/infra/{setup-native.sh,.env.example,squid.conf.template,native} /tmp/ctf-native/infra/
cd /tmp/ctf-native/infra
bash -n setup-native.sh
bash setup-native.sh --prepare
install -m 0600 /fixtures/proxy/proxy.key pki/proxy.key
install -m 0644 /fixtures/proxy/proxy.crt /fixtures/proxy/origin-ca.crt pki/
install -m 0644 /fixtures/viewer/inspect-ca.crt pki/inspection-ca.crt

cat > .env <<EOF
CTF_PLAYER_LISTEN_IP=$1
CTF_PLAYER_CIDR=$2
CTF_ORIGIN_HOST=docs.ctf.test
CTF_ORIGIN_IP=$3
CTF_WEBMIN_PORT=10090
CTF_PROXY_PORT=3139
EOF

export DEBIAN_FRONTEND=noninteractive
bash setup-native.sh --install --configure-only
bash setup-native.sh --check --probe-origin
sed 's/^CTF_ORIGIN_HOST=.*/CTF_ORIGIN_HOST=wrong.ctf.test/' .env > wrong-san.env
if outcome=$(bash setup-native.sh --check --env-file wrong-san.env 2>&1) ||
        [[ "$outcome" != *'нет точного SAN'* ]]; then
    printf 'Expected the incorrect certificate name to be rejected; got: %s\n' "$outcome" >&2
    exit 1
fi
printf 'Invalid TLS certificate hostname rejected\n'
dpkg-query -W -f='Native package: ${binary:Package} ${Version}\n' squid-openssl
if ! command -v systemd-analyze >/dev/null; then
    apt-get install -y --no-install-recommends systemd
fi
systemd-analyze verify --man=no /etc/systemd/system/ctf-squid-native.service /etc/systemd/system/ctf-webmin-native.service
printf 'Native systemd units verified\n'
