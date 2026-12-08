#!/usr/bin/env bash
set -Eeuo pipefail

base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
env_file="$base/.env"
project=ctf-site-gateway
mode=check
install_docker=false
probe_origin=false

usage() {
    cat <<'EOF'
Usage: bash setup-server.sh [--prepare | --check | --deploy]
                            [--env-file PATH] [--project NAME]
                            [--probe-origin] [--install-docker]

  --prepare         Create .env from the example and create pki/ if absent.
  --check           Read-only preflight (default).
  --deploy          Build and start Squid and Webmin, then wait for health.
  --probe-origin    Verify TLS directly to the configured site over HTTPS/443.
  --install-docker  On Debian 13, install prerequisites and, if missing, the
                    official Docker Engine and Compose. Requires --deploy and root.
EOF
}

die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }
need() { command -v "$1" >/dev/null || die "Не найдена команда $1."; }

while (( $# )); do
    case "$1" in
        --prepare) mode=prepare ;;
        --check) mode=check ;;
        --deploy) mode=deploy ;;
        --install-docker) install_docker=true ;;
        --probe-origin) probe_origin=true ;;
        --env-file|--project)
            (( $# >= 2 )) && [[ -n "$2" && "$2" != --* ]] || die "Нет значения для $1."
            if [[ "$1" == --env-file ]]; then env_file=$2; else project=$2; fi
            shift
            ;;
        -h|--help) usage; exit 0 ;;
        *) die "Неизвестный параметр: $1. См. --help." ;;
    esac
    shift
done

[[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die 'Имя проекта должно начинаться с латинской строчной буквы или цифры.'
[[ ! -L "$env_file" ]] || die 'Файл .env должен быть обычным файлом.'
if $install_docker && [[ "$mode" != deploy ]]; then
    die '--install-docker используется только с --deploy.'
fi

if [[ "$mode" == prepare ]]; then
    if [[ ! -e "$env_file" ]]; then
        (umask 077; set -o noclobber; cat "$base/.env.example" > "$env_file") || die "Не удалось создать $env_file."
    fi
    [[ -f "$env_file" ]] || die "Нужен обычный файл $env_file."
    (umask 077; mkdir -p -- "$base/pki")
    say "Заполните $env_file и положите три файла сертификатов и ключа в $base/pki. Затем запустите --check."
    exit 0
fi

[[ -f "$env_file" && -r "$env_file" ]] || die 'Нет читаемого .env. Запустите --prepare и заполните параметры.'
env_file=$(realpath -e -- "$env_file")
pki="$base/pki"
for file in proxy.crt proxy.key origin-ca.crt; do
    [[ -s "$pki/$file" && -f "$pki/$file" && -r "$pki/$file" ]] || die "Не найден читаемый файл pki/$file."
done

install_host_tools() {
    (( EUID == 0 )) || die '--install-docker требует запуска через sudo.'
    # shellcheck disable=SC1091
    . /etc/os-release
    [[ "${ID:-}" == debian && "${VERSION_CODENAME:-}" == trixie ]] ||
        die 'Автоустановка пакетов рассчитана на Debian 13 (trixie).'

    local missing=() command
    for command in python3 ip openssl curl; do
        command -v "$command" >/dev/null || missing+=("$command")
    done
    if (( ${#missing[@]} )); then
        apt-get update
        apt-get install -y --no-install-recommends ca-certificates curl openssl iproute2 python3
    fi
}

install_engine() {
    if command -v docker >/dev/null; then
        if ! docker compose version >/dev/null 2>&1; then
            die 'Docker уже установлен без плагина Compose. Установите плагин для своего Docker, затем повторите.'
        fi
        return
    fi
    local package found
    for package in docker.io docker-compose docker-doc docker-buildx podman-docker containerd runc; do
        found=$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true)
        [[ "$found" != installed ]] ||
            die "Найден пакет $package. Установите совместимый Docker вручную: скрипт не удаляет существующие пакеты."
    done

    local key=/etc/apt/keyrings/docker.asc source_file=/etc/apt/sources.list.d/docker.sources
    if ! grep -RsqF 'download.docker.com/linux/debian' /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null; then
        [[ ! -e "$source_file" && ! -L "$source_file" && ! -L "$key" ]] ||
            die 'Найдены файлы репозитория Docker с нестандартной настройкой. Проверьте конфигурацию APT вручную.'
        install -m 0755 -d /etc/apt/keyrings
        if [[ ! -e "$key" ]]; then
            local downloaded
            downloaded=$(mktemp)
            if ! curl --proto '=https' --fail --silent --show-error --location \
                https://download.docker.com/linux/debian/gpg -o "$downloaded"; then
                rm -f -- "$downloaded"
                die 'Не удалось получить ключ репозитория Docker.'
            fi
            install -m 0644 "$downloaded" "$key"
            rm -f -- "$downloaded"
        fi
        (set -o noclobber; cat > "$source_file" <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: trixie
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: $key
EOF
        )
    fi
    apt-get update
    apt-get install -y --no-install-recommends docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
}

if $install_docker; then
    install_host_tools
fi

for cmd in python3 ip openssl; do need "$cmd"; done

validated=$(python3 - "$env_file" <<'PY'
import ipaddress
import json
import pathlib
import re
import subprocess
import sys

keys = {
    "CTF_PLAYER_LISTEN_IP", "CTF_PLAYER_CIDR", "CTF_PROXY_PORT",
    "CTF_WEBMIN_PORT", "CTF_ORIGIN_HOST", "CTF_ORIGIN_IP",
}

def fail(message):
    sys.exit(f"Ошибка: {message}")

values = {}
for lineno, raw in enumerate(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines(), 1):
    line = raw.strip()
    if not line or line.startswith("#"):
        continue
    key, sep, value = line.partition("=")
    if not sep or key not in keys or key in values or not re.fullmatch(r"[a-zA-Z0-9./-]+", value):
        fail(f"строка {lineno} в .env: ожидается одна запись KEY=VALUE без кавычек, комментария или подстановок.")
    values[key] = value
for key in sorted(keys - values.keys() - {"CTF_PROXY_PORT", "CTF_WEBMIN_PORT"}):
    fail(f"в .env отсутствует {key}.")
try:
    listen = ipaddress.IPv4Address(values["CTF_PLAYER_LISTEN_IP"])
    net = ipaddress.IPv4Network(values["CTF_PLAYER_CIDR"])
    origin = ipaddress.IPv4Address(values["CTF_ORIGIN_IP"])
    proxy_port = int(values.get("CTF_PROXY_PORT", "3128"))
    webmin_port = int(values.get("CTF_WEBMIN_PORT", "10000"))
except ValueError:
    fail("проверьте форматы IPv4, CIDR и номеров портов в .env.")
if listen not in net or net.prefixlen < 8 or listen.is_loopback or listen.is_multicast or listen.is_unspecified:
    fail("CTF_PLAYER_LISTEN_IP должен быть назначенным IPv4-адресом сервера из VLAN игроков.")
if origin == listen or origin.is_loopback or origin.is_multicast or origin.is_unspecified:
    fail("CTF_ORIGIN_IP должен указывать на отдельный HTTPS-сайт организаторов.")
if listen in (net.network_address, net.broadcast_address) and net.prefixlen < 31:
    fail("CTF_PLAYER_LISTEN_IP не должен быть адресом сети или broadcast.")
if not 1 <= proxy_port <= 65535 or not 1 <= webmin_port <= 65535:
    fail("порты должны быть в диапазоне 1–65535.")
host = values["CTF_ORIGIN_HOST"]
label = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
if host != host.lower() or len(host) > 253 or not re.fullmatch(rf"{label}(?:\.{label})+", host):
    fail("CTF_ORIGIN_HOST должен быть точным DNS-именем в нижнем регистре.")
try:
    ipaddress.ip_address(host)
except ValueError:
    pass
else:
    fail("CTF_ORIGIN_HOST не должен быть IP-адресом.")
if host == "docs.ctf.example" or origin in ipaddress.IPv4Network("192.0.2.0/24"):
    fail("замените в .env демонстрационные значения имени и адреса сайта.")
addresses = json.loads(subprocess.check_output(["ip", "-j", "-4", "address", "show"]))
matches = [(dev["ifname"], a) for dev in addresses for a in dev.get("addr_info", [])
           if a.get("local") == str(listen) and "UP" in dev.get("flags", [])]
if len(matches) != 1:
    fail(f"адрес {listen} должен быть назначен одному включённому интерфейсу на этом сервере.")
iface, addr = matches[0]
if iface == "lo" or addr.get("prefixlen") != net.prefixlen:
    fail("проверьте маску интерфейса VLAN игроков и CTF_PLAYER_CIDR.")
for value in (str(listen), str(net), str(proxy_port), str(webmin_port), host, str(origin), iface):
    print(value)
PY
) || exit 1
mapfile -t settings <<< "$validated"
listen=${settings[0]}
cidr=${settings[1]}
proxy_port=${settings[2]}
webmin_port=${settings[3]}
origin_host=${settings[4]}
origin_ip=${settings[5]}
player_iface=${settings[6]}

key_mode=$(stat -Lc '%a' "$pki/proxy.key")
[[ "$key_mode" == 400 || "$key_mode" == 600 ]] ||
    die 'Ограничьте доступ к pki/proxy.key: chmod 600 pki/proxy.key.'
for public_file in proxy.crt origin-ca.crt; do
    if grep -qE '^-----BEGIN .*PRIVATE KEY-----' "$pki/$public_file"; then
        die "В pki/$public_file обнаружен закрытый ключ."
    fi
done

cert_info=$(LC_ALL=C openssl x509 -in "$pki/proxy.crt" -noout -startdate -ext subjectAltName) ||
    die 'Не удалось прочитать сертификат pki/proxy.crt.'
san=$(sed -n '/Subject Alternative Name:/,$p' <<< "$cert_info" | tail -n +2 | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
grep -Fqx "DNS:$origin_host" <<< "$san" || die "В proxy.crt нет точного SAN DNS:$origin_host."
not_before=$(sed -n 's/^notBefore=//p' <<< "$cert_info")
not_before_epoch=$(LC_ALL=C date -u -d "$not_before" +%s) || die 'Не удалось прочитать начало действия сертификата.'
(( not_before_epoch <= $(date -u +%s) )) || die 'Срок действия proxy.crt ещё не начался.'
openssl x509 -in "$pki/proxy.crt" -noout -checkend 0 >/dev/null || die 'Сертификат proxy.crt просрочен.'
purpose=$(LC_ALL=C openssl x509 -in "$pki/proxy.crt" -noout -purpose)
grep -Fqx 'SSL server : Yes' <<< "$purpose" || die 'Сертификат proxy.crt не годится для TLS-сервера.'
if grep -Fqx 'SSL server CA : Yes' <<< "$purpose"; then
    die 'В proxy.crt нужен сертификат сайта, а не сертификат CA.'
fi
cert_public=$(openssl x509 -in "$pki/proxy.crt" -noout -pubkey) || die 'Не удалось извлечь публичный ключ сертификата.'
key_public=$(openssl pkey -in "$pki/proxy.key" -passin pass: -pubout 2>/dev/null) ||
    die 'Не удалось прочитать proxy.key. Контейнеру нужен закрытый ключ PEM без пароля.'
[[ "$cert_public" == "$key_public" ]] || die 'Сертификат proxy.crt и ключ proxy.key не совпадают.'
openssl x509 -in "$pki/origin-ca.crt" -noout >/dev/null || die 'В origin-ca.crt нужен сертификат CA в формате PEM.'
if [[ -f "$pki/inspection-ca.crt" ]]; then
    openssl verify -no-CApath -no-CAstore -CAfile "$pki/inspection-ca.crt" \
        -untrusted "$pki/proxy.crt" -purpose sslserver -verify_hostname "$origin_host" "$pki/proxy.crt" >/dev/null ||
        die 'Цепочка proxy.crt не проходит проверку по inspection-ca.crt.'
fi

if $probe_origin; then
    need curl
    curl --disable --noproxy '*' --proto '=https' --connect-timeout 4 --max-time 10 \
        --silent --show-error --head --output /dev/null --cacert "$pki/origin-ca.crt" \
        --resolve "$origin_host:443:$origin_ip" "https://$origin_host/" ||
        die 'Не удалось проверить TLS сайта с хоста. Проверьте маршрут и origin-ca.crt.'
fi

unset DOCKER_CONTEXT DOCKER_HOST DOCKER_TLS_VERIFY DOCKER_CERT_PATH
unset CTF_PLAYER_LISTEN_IP CTF_PLAYER_CIDR CTF_PROXY_PORT CTF_WEBMIN_PORT CTF_ORIGIN_HOST CTF_ORIGIN_IP
if $install_docker; then
    install_engine
fi
need docker
docker_cmd=(docker --host unix:///var/run/docker.sock)
compose=("${docker_cmd[@]}" compose --project-directory "$base" --env-file "$env_file" --project-name "$project" -f "$base/compose.yaml")
engine=$("${docker_cmd[@]}" info --format '{{.OSType}} {{.ServerVersion}} {{json .SecurityOptions}}' 2>/dev/null) ||
    die 'Локальный Docker Engine недоступен. Проверьте службу Docker и доступ к сокету.'
read -r engine_os engine_version engine_security <<< "$engine"
[[ "$engine_os" == linux && "$engine_security" != *rootless* ]] || die 'Нужен локальный Linux Docker Engine с обычным системным сокетом.'
engine_major=${engine_version%%.*}
[[ "$engine_major" =~ ^[0-9]+$ ]] && (( 10#$engine_major >= 28 )) ||
    die 'Для публикации Webmin только на loopback нужен Docker Engine 28 или новее.'
"${docker_cmd[@]}" compose version >/dev/null || die 'Не найден плагин Docker Compose.'
"${compose[@]}" config --quiet || die 'Конфигурация Compose не прошла проверку.'

running_id=$("${compose[@]}" ps -q squid)
if [[ -n "$running_id" ]]; then
    running_dir=$("${docker_cmd[@]}" inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$running_id")
    [[ "$running_dir" == "$base" ]] || die 'Проект с этим именем уже запущен из другого каталога. Укажите --project.'
    deployed=$("${compose[@]}" exec -T squid cat /etc/squid/managed/deployment.json) ||
        die 'Не удалось прочитать настройки действующего контейнера. Выберите другое имя --project.'
    python3 -c 'import json, sys; expected=dict(zip(("origin", "origin_ip", "players"), sys.argv[2:])); sys.exit(0 if json.loads(sys.argv[1]) == expected else 1)' \
        "$deployed" "$origin_host" "$origin_ip" "$cidr" ||
        die 'Сайт, его IP или CIDR отличаются от действующего проекта. Используйте --project с новым именем.'
fi

say "Проверки пройдены. Интерфейс игроков: $player_iface ($listen, $cidr)."
say "Squid: $listen:$proxy_port. Webmin: http://127.0.0.1:$webmin_port/."
if [[ "$mode" == check ]]; then
    say 'Контейнеры не запускались. Для установки используйте --deploy.'
    exit 0
fi

if ! "${compose[@]}" up --build -d --wait --wait-timeout 120 squid; then
    if [[ -z "$running_id" ]]; then
        "${compose[@]}" stop squid || true
    fi
    printf 'Проверьте журнал: ' >&2
    printf '%q ' "${compose[@]}" logs --tail 60 squid >&2
    printf '\n' >&2
    die 'Squid и Webmin не подтвердили готовность.'
fi

say 'Squid и Webmin запущены. Логин Webmin: ctf-demo.'
printf 'Команда для получения пароля Webmin: '
printf '%q ' "${compose[@]}" exec -T squid cat /run/ctf-webmin-password
printf '\n'
say 'Перед подключением игроков проверьте запрет прямого выхода на действующем шлюзе и маршрут WireGuard.'
