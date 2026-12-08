#!/usr/bin/env bash
set -Eeuo pipefail

base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
env_file="$base/.env"
mode=check
configure_only=false
probe_origin=false
config=/etc/ctf-gateway-native
state=/var/lib/ctf-gateway-native
logs=/var/log/ctf-gateway-native
prefix=/opt/ctf-gateway-native/webmin
service_user=ctf-gateway
webmin_version=2.680
owner='Managed by setup-native.sh'
scratch=

die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }
cleanup() { if [[ -n "$scratch" ]]; then rm -rf -- "$scratch"; fi; }
trap cleanup EXIT

usage() {
    cat <<'EOF'
Usage: bash setup-native.sh [--prepare | --check | --install]
                            [--env-file PATH] [--probe-origin] [--configure-only]

  --prepare         Create .env and pki/ next to this script if absent.
  --check           Read-only network and certificate preflight (default).
  --install         Install Squid and Webmin directly on Debian 13.
  --configure-only  With --install, leave the dedicated systemd units stopped.
  --probe-origin    Check TLS to the configured site over HTTPS/443.
EOF
}

while (( $# )); do
    case "$1" in
        --prepare) mode=prepare ;;
        --check) mode=check ;;
        --install) mode=install ;;
        --configure-only) configure_only=true ;;
        --probe-origin) probe_origin=true ;;
        --env-file)
            (( $# >= 2 )) && [[ -n "$2" && "$2" != --* ]] || die 'Укажите путь после --env-file.'
            env_file=$2
            shift
            ;;
        -h|--help) usage; exit 0 ;;
        *) die "Неизвестный параметр: $1. См. --help." ;;
    esac
    shift
done

if $configure_only && [[ "$mode" != install ]]; then
    die '--configure-only используется вместе с --install.'
fi
[[ ! -L "$env_file" ]] || die 'Используйте обычный файл .env.'
if [[ "$mode" == prepare ]]; then
    if [[ ! -e "$env_file" ]]; then
        (umask 077; set -o noclobber; cat "$base/.env.example" > "$env_file")
    fi
    [[ -f "$env_file" ]] || die 'Используйте обычный файл .env.'
    (umask 077; mkdir -p -- "$base/pki")
    say "Заполните $env_file и положите сертификаты в $base/pki. Затем запустите --check."
    exit 0
fi

[[ -f "$env_file" && -r "$env_file" ]] || die 'Сначала запустите --prepare и заполните .env.'
for file in proxy.crt proxy.key origin-ca.crt; do
    [[ -s "$base/pki/$file" && -f "$base/pki/$file" && -r "$base/pki/$file" ]] ||
        die "Нужен читаемый файл pki/$file."
done

if [[ "$mode" == install ]]; then
    (( EUID == 0 )) || die 'Используйте sudo для --install.'
    # shellcheck disable=SC1091
    . /etc/os-release
    [[ "${ID:-}" == debian && "${VERSION_CODENAME:-}" == trixie ]] ||
        die 'Установка рассчитана на Debian 13 (trixie).'
    if ! $configure_only && [[ ! -d /run/systemd/system ]]; then
        die 'Для запуска нужен systemd. Для подготовки файлов используйте --install --configure-only.'
    fi
    if ! command -v ip >/dev/null || ! command -v python3 >/dev/null ||
        ! command -v curl >/dev/null || ! command -v openssl >/dev/null; then
        apt-get update
        apt-get install -y --no-install-recommends iproute2 python3 curl openssl ca-certificates
    fi
fi
for command in ip python3 openssl; do
    command -v "$command" >/dev/null || die "Установите команду $command или запустите --install."
done
site=$(python3 "$base/native/site.py" "$env_file" "$base/pki" "$probe_origin")
mapfile -t args < <(python3 -c 'import json,sys; s=json.loads(sys.argv[1]); print(*(s[k] for k in ("listen","players","origin","origin_ip","proxy_port","webmin_port","iface")), sep="\n")' "$site")
listen=${args[0]}
players=${args[1]}
origin=${args[2]}
origin_ip=${args[3]}
proxy_port=${args[4]}
webmin_port=${args[5]}
iface=${args[6]}

if [[ -f "$config/site.json" && $(cat "$config/site.json") != "$site" ]]; then
    die 'Параметры существующей установки отличаются. Сохраните конфигурацию и спланируйте перенос, прежде чем менять адреса.'
fi
say "Проверки пройдены. Squid: $listen:$proxy_port ($iface, $players). Webmin: http://127.0.0.1:$webmin_port/."
if [[ "$mode" == check ]]; then
    exit 0
fi

if [[ -e "$config" && ! -f "$config/.managed-by-ctf" ]]; then
    die "Каталог $config уже существует и не управляется скриптом."
fi
if getent passwd "$service_user" >/dev/null && [[ ! -f "$config/.managed-by-ctf" ]]; then
    die "Учётная запись $service_user уже существует."
fi
for unit in ctf-squid-native.service ctf-webmin-native.service; do
    existing="/etc/systemd/system/$unit"
    if [[ -e "$existing" || -L "$existing" ]]; then
        [[ ! -L "$existing" ]] && grep -Fxq "# $owner" "$existing" ||
            die "Файл $existing уже принадлежит другой установке."
    fi
done

if [[ ! -f "$config/site.json" ]]; then
    for spec in "$listen:$proxy_port" "127.0.0.1:$webmin_port"; do
        port=${spec##*:}
        if ss -H -ltn "sport = :$port" | awk -v expected="$spec" -v port="$port" \
            '$4 == expected || $4 == "0.0.0.0:" port || $4 == "*:" port || $4 == "[::]:" port { found=1 } END { exit !found }'; then
            die "Порт $spec уже занят."
        fi
    done
fi

scratch=$(mktemp -d)
if [[ ! -x /usr/sbin/squid-openssl ]]; then
    if dpkg-query -W -f='${db:Status-Status}\n' squid 2>/dev/null | grep -Fxq installed; then
        die 'Уже установлен пакет squid. Согласуйте переход на squid-openssl вручную.'
    fi
    # The Debian package has an all-interface default. Only our bound unit should start.
    stock_unit=/etc/systemd/system/squid.service
    if [[ -L "$stock_unit" ]]; then
        [[ $(readlink -- "$stock_unit") == /dev/null ]] ||
            die "Уже существует управляемая администратором ссылка $stock_unit."
    elif [[ -e "$stock_unit" ]]; then
        die "Уже существует управляемый администратором файл $stock_unit."
    else
        install -d -m 0755 /etc/systemd/system
        ln -s /dev/null "$stock_unit"
    fi
    if ! $configure_only; then
        systemctl daemon-reload
    fi
fi
apt-get update
apt-get install -y --no-install-recommends \
    squid-openssl iproute2 openssl curl ca-certificates perl libnet-ssleay-perl \
    libauthen-pam-perl libpam-runtime libio-pty-perl unzip shared-mime-info \
    tar libdigest-sha-perl libdigest-md5-perl gzip

if [[ ! -f "$prefix/miniserv.pl" ]]; then
    [[ ! -e "$prefix" ]] || die "Каталог $prefix уже существует."
    # Fetch and verify the vendor package with APT; do not run the stock postinst.
    chmod 0755 "$scratch"
    install -d -m 0755 "$scratch/lists"
    curl --proto '=https' --fail --silent --show-error --location \
        https://download.webmin.com/developers-key.asc -o "$scratch/webmin.asc"
    chmod 0644 "$scratch/webmin.asc"
    printf 'deb [signed-by=%s/webmin.asc] https://download.webmin.com/download/newkey/repository stable contrib\n' "$scratch" > "$scratch/webmin.list"
    apt=(
        apt-get -o "Dir::Etc::sourcelist=$scratch/webmin.list"
        -o 'Dir::Etc::sourceparts=-' -o "Dir::State::lists=$scratch/lists"
    )
    "${apt[@]}" update
    install -d -o _apt -m 0700 "$scratch/download"
    (cd -- "$scratch/download"; "${apt[@]}" download "webmin=$webmin_version")
    chmod 0700 "$scratch"
    dpkg-deb -x "$scratch/download/webmin_${webmin_version}_all.deb" "$scratch/webmin-package"
    [[ -f "$scratch/webmin-package/usr/share/webmin/squid/module.info" ]] || die 'В пакете Webmin нет модуля Squid.'
    install -d -m 0755 /opt/ctf-gateway-native
    mv -T -- "$scratch/webmin-package/usr/share/webmin" "$prefix"
fi

install -d -m 0750 "$config"
printf '%s\n' "$owner" > "$config/.managed-by-ctf"
if ! getent passwd "$service_user" >/dev/null; then
    useradd --system --user-group --home-dir "$state" --shell /usr/sbin/nologin "$service_user"
fi
chgrp "$service_user" "$config"
install -d -o root -g "$service_user" -m 0750 "$config/pki" "$config/webmin" "$config/webmin/squid"
install -d -o "$service_user" -g "$service_user" -m 0750 \
    "$state" "$state/squid" "$state/webmin" "$logs" "$logs/squid" "$logs/webmin"
for file in proxy.crt proxy.key origin-ca.crt; do
    install -o root -g "$service_user" -m 0640 "$base/pki/$file" "$config/pki/$file"
done

if [[ ! -f "$state/squid/squid.conf" ]]; then
    python3 - "$base/squid.conf.template" "$site" > "$scratch/squid.conf" <<'PY'
import json
import sys
from pathlib import Path
from string import Template

site = json.loads(sys.argv[2])
conf = Template(Path(sys.argv[1]).read_text()).substitute(site)
for old, new in {
    'http_port 3128 ': f"http_port {site['listen']}:{site['proxy_port']} ",
    '/run/ctf-pki/': '/etc/ctf-gateway-native/pki/',
    '/state/': '/var/lib/ctf-gateway-native/squid/',
    '/var/spool/squid': '/var/lib/ctf-gateway-native/squid',
    '/run/squid.pid': '/run/ctf-squid-native/squid.pid',
    '/var/log/squid/': '/var/log/ctf-gateway-native/squid/',
}.items():
    conf = conf.replace(old, new)
print(conf, end='')
print('hosts_file /etc/ctf-gateway-native/origin.hosts')
print('pinger_enable off')
PY
    install -o "$service_user" -g "$service_user" -m 0640 "$scratch/squid.conf" "$state/squid/squid.conf"
    printf '%s %s\n' "$origin_ip" "$origin" > "$scratch/origin.hosts"
    install -o root -g "$service_user" -m 0640 "$scratch/origin.hosts" "$config/origin.hosts"
fi
if [[ ! -e "$config/squid.conf" && ! -L "$config/squid.conf" ]]; then
    ln -s "$state/squid/squid.conf" "$config/squid.conf"
fi
for list in allowed denied; do
    if [[ "$list" == allowed ]]; then item=$origin; name=allow-hosts.txt
    else item=blocked.invalid; name=deny-hosts.txt; fi
    if [[ ! -e "$state/squid/$name" ]]; then
        printf '%s\n' "$item" > "$scratch/hosts"
        install -o "$service_user" -g "$service_user" -m 0640 "$scratch/hosts" "$state/squid/$name"
    fi
done

if [[ ! -s "$config/webmin.password" ]]; then
    (umask 077; openssl rand -hex 16 > "$config/webmin.password")
fi
secret_hash=$(openssl passwd -6 -stdin < "$config/webmin.password")
printf 'ctf-demo:%s:0\n' "$secret_hash" > "$scratch/miniserv.users"
unset secret_hash

cat > "$scratch/miniserv.conf" <<EOF
root=$prefix
mimetypes=$prefix/mime.types
addtype_cgi=internal/cgi
realm=CTF Webmin
port=$webmin_port
bind=127.0.0.1
allow=127.0.0.1
ipv6=0
ssl=0
listen=
log=1
logfile=$logs/webmin/miniserv.log
errorlog=$logs/webmin/miniserv.error
pidfile=/run/ctf-webmin-native/miniserv.pid
env_WEBMIN_CONFIG=$config/webmin
env_WEBMIN_VAR=$state/webmin
userfile=$config/webmin/miniserv.users
logout=$state/webmin/logout-flag
session=1
no_pam=1
pam_only=0
sudo=0
nolistdir=1
denyfile=\.pl$
premodules=WebminCore
preroot=authentic-theme
server=MiniServ/$webmin_version
EOF
cat > "$scratch/webmin.config" <<'EOF'
os_type=debian-linux
os_version=13
real_os_type=Debian Linux
real_os_version=13
lang=en
theme=authentic-theme
product=webmin
referers_none=1
path=/usr/bin:/usr/sbin:/bin:/sbin
noselfwebminup=1
EOF
cat > "$scratch/webmin-squid.config" <<EOF
squid_conf=$state/squid/squid.conf
squid_path=/usr/sbin/squid-openssl
squid_restart=/usr/sbin/squid-openssl -k reconfigure -f $state/squid/squid.conf
pid_file=/run/ctf-squid-native/squid.pid
cache_dir=$state/squid
log_dir=$logs/squid
EOF
printf 'ctf-demo: squid\n' > "$scratch/webmin.acl"
printf '%s\n' "$webmin_version" > "$scratch/version"
printf '%s\n' "$state/webmin" > "$scratch/var-path"
printf '/usr/bin/perl\n' > "$scratch/perl-path"
{
    printf 'actrl=1\nrestart=1\nstart=0\nnoconfig=1\nroot=%s/squid\n' "$state"
    for page in portsnets othercaches musage logging copts hprogs admopts proxyauth miscopt \
                cms rebuild calamaris delay headeracc refresh iptables cachemgr authparam manual; do
        printf '%s=0\n' "$page"
    done
} > "$scratch/ctf-demo.acl"
install -o root -g "$service_user" -m 0640 "$scratch/miniserv.conf" "$scratch/miniserv.users" \
    "$scratch/webmin.acl" "$scratch/version" "$scratch/var-path" "$scratch/perl-path" "$config/webmin/"
install -o root -g "$service_user" -m 0640 "$scratch/webmin.config" "$config/webmin/config"
install -o root -g "$service_user" -m 0640 "$scratch/webmin-squid.config" "$config/webmin/squid/config"
install -o root -g "$service_user" -m 0640 "$scratch/ctf-demo.acl" "$config/webmin/squid/ctf-demo.acl"
printf '%s\n' "$site" > "$config/site.json"

for unit in ctf-squid-native.service ctf-webmin-native.service; do
    { printf '# %s\n' "$owner"; cat "$base/native/$unit"; } > "$scratch/$unit"
    install -o root -g root -m 0644 "$scratch/$unit" "/etc/systemd/system/$unit"
done
runuser -u "$service_user" -- /usr/sbin/squid-openssl -k parse -f "$config/squid.conf"

if $configure_only; then
    say 'Пакеты, конфигурации и unit-файлы подготовлены. Службы не запускались.'
    exit 0
fi

systemctl daemon-reload
if systemctl is-active --quiet ctf-squid-native.service; then
    systemctl reload ctf-squid-native.service
else
    systemctl start ctf-squid-native.service
fi
systemctl start ctf-webmin-native.service
ready=false
for _ in {1..20}; do
    if curl --disable --noproxy '*' --silent --fail --max-time 2 --output /dev/null "http://127.0.0.1:$webmin_port/" &&
        python3 -c 'import socket,sys; socket.create_connection((sys.argv[1],int(sys.argv[2])), 2).close()' "$listen" "$proxy_port" 2>/dev/null; then
        ready=true
        break
    fi
    sleep 1
done
$ready || die 'Службы не подтвердили готовность. Проверьте journalctl -u ctf-squid-native -u ctf-webmin-native.'
systemctl enable ctf-squid-native.service ctf-webmin-native.service
say 'Squid и Webmin готовы. Логин Webmin: ctf-demo.'
say "Пароль: sudo cat $config/webmin.password"
