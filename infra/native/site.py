#!/usr/bin/env python3
"""Validate the site inputs shared by the Squid and Webmin units."""
import ipaddress
import json
import os
import re
import ssl
import subprocess
import sys
import time
from pathlib import Path


KEYS = {
    'CTF_PLAYER_LISTEN_IP', 'CTF_PLAYER_CIDR', 'CTF_ORIGIN_HOST', 'CTF_ORIGIN_IP',
    'CTF_PROXY_PORT', 'CTF_WEBMIN_PORT',
}
LABEL = r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?'


def command(*args):
    env = dict(os.environ, LC_ALL='C')
    return subprocess.run(args, check=True, env=env, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True, timeout=12).stdout


def read_settings(path):
    values = {}
    for line_no, raw in enumerate(path.read_text(encoding='utf-8').splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        key, sep, value = line.partition('=')
        if (not sep or key not in KEYS or key in values
                or not re.fullmatch(r'[A-Za-z0-9./-]+', value)):
            raise ValueError(f'Строка {line_no} в .env: ожидается KEY=VALUE без кавычек и подстановок.')
        values[key] = value
    for key in sorted(KEYS - values.keys() - {'CTF_PROXY_PORT', 'CTF_WEBMIN_PORT'}):
        raise ValueError(f'В .env отсутствует {key}.')

    listen = ipaddress.IPv4Address(values['CTF_PLAYER_LISTEN_IP'])
    players = ipaddress.IPv4Network(values['CTF_PLAYER_CIDR'])
    origin_ip = ipaddress.IPv4Address(values['CTF_ORIGIN_IP'])
    origin = values['CTF_ORIGIN_HOST']
    proxy_port = int(values.get('CTF_PROXY_PORT', '3128'))
    webmin_port = int(values.get('CTF_WEBMIN_PORT', '10000'))
    if not (1024 <= proxy_port <= 65535 and 1024 <= webmin_port <= 65535):
        raise ValueError('Для непривилегированных служб укажите порты в диапазоне 1024–65535.')
    if (listen not in players or players.prefixlen < 8 or listen.is_loopback
            or listen.is_unspecified or listen.is_multicast):
        raise ValueError('Адрес Squid должен принадлежать VLAN игроков.')
    if players.prefixlen < 31 and listen in (players.network_address, players.broadcast_address):
        raise ValueError('Адрес Squid не должен быть адресом сети или broadcast.')
    if (origin_ip == listen or origin_ip.is_loopback or origin_ip.is_unspecified
            or origin_ip.is_multicast or origin_ip in ipaddress.IPv4Network('192.0.2.0/24')):
        raise ValueError('Укажите настоящий IPv4-адрес отдельного сайта организаторов.')
    if not re.fullmatch(rf'{LABEL}(?:\.{LABEL})+', origin) or len(origin) > 253:
        raise ValueError('CTF_ORIGIN_HOST должен содержать одно точное DNS-имя в нижнем регистре.')
    try:
        ipaddress.ip_address(origin)
    except ValueError:
        pass
    else:
        raise ValueError('CTF_ORIGIN_HOST должен быть DNS-именем.')
    if origin == 'docs.ctf.example':
        raise ValueError('Замените демонстрационное DNS-имя в .env.')
    interfaces = json.loads(command('ip', '-j', '-4', 'address', 'show'))
    matches = [
        dev['ifname'] for dev in interfaces if 'UP' in dev.get('flags', [])
        for addr in dev.get('addr_info', [])
        if addr.get('local') == str(listen) and addr.get('prefixlen') == players.prefixlen
    ]
    if len(matches) != 1 or matches[0] == 'lo':
        raise ValueError('IP и маска VLAN игроков должны быть назначены одному активному интерфейсу сервера.')
    return dict(listen=str(listen), players=str(players), origin_ip=str(origin_ip),
                origin=origin, proxy_port=proxy_port, webmin_port=webmin_port, iface=matches[0])


def validate_pki(path, settings, probe):
    cert = str(path / 'proxy.crt')
    key_path = path / 'proxy.key'
    key = str(key_path)
    upstream_ca = str(path / 'origin-ca.crt')
    if key_path.stat().st_mode & 0o777 not in (0o400, 0o600):
        raise ValueError('Ключ pki/proxy.key должен иметь права 400 или 600.')
    for public in (Path(cert), Path(upstream_ca), path / 'inspection-ca.crt'):
        if public.exists() and re.search(rb'^-----BEGIN .*PRIVATE KEY-----', public.read_bytes(), re.M):
            raise ValueError(f'Закрытый ключ в публичном файле {public.name}.')
    san = command('openssl', 'x509', '-in', cert, '-noout', '-ext', 'subjectAltName')
    dns = {part.strip()[4:] for part in ','.join(san.splitlines()[1:]).split(',')
           if part.strip().startswith('DNS:')}
    if settings['origin'] not in dns:
        raise ValueError(f"В proxy.crt нет точного SAN DNS:{settings['origin']}.")
    start = command('openssl', 'x509', '-in', cert, '-noout', '-startdate').strip().split('=', 1)[1]
    if ssl.cert_time_to_seconds(start) > time.time():
        raise ValueError('Срок действия proxy.crt ещё не начался.')
    command('openssl', 'x509', '-in', cert, '-noout', '-checkend', '0')
    purposes = command('openssl', 'x509', '-in', cert, '-noout', '-purpose').splitlines()
    if 'SSL server : Yes' not in purposes or 'SSL server CA : Yes' in purposes:
        raise ValueError('В proxy.crt нужен сертификат TLS-сервера, подписанный вашим CA.')
    cert_pub = command('openssl', 'x509', '-in', cert, '-noout', '-pubkey')
    key_pub = command('openssl', 'pkey', '-in', key, '-passin', 'pass:', '-pubout')
    if cert_pub != key_pub:
        raise ValueError('Ключ proxy.key и сертификат proxy.crt не совпадают.')
    command('openssl', 'x509', '-in', upstream_ca, '-noout')
    inspection_ca = path / 'inspection-ca.crt'
    if inspection_ca.is_file():
        command('openssl', 'verify', '-no-CApath', '-no-CAstore', '-CAfile', str(inspection_ca),
                '-untrusted', cert, '-purpose', 'sslserver', '-verify_hostname', settings['origin'], cert)
    if probe:
        host, ip = settings['origin'], settings['origin_ip']
        command('curl', '--disable', '--noproxy', '*', '--proto', '=https',
                '--connect-timeout', '4', '--max-time', '10', '--silent', '--show-error',
                '--head', '--output', '/dev/null', '--cacert', upstream_ca,
                '--resolve', f'{host}:443:{ip}', f'https://{host}/')


if __name__ == '__main__':
    try:
        settings = read_settings(Path(sys.argv[1]))
        validate_pki(Path(sys.argv[2]), settings, sys.argv[3] == 'true')
        print(json.dumps(settings))
    except subprocess.CalledProcessError:
        sys.exit('Ошибка проверки OpenSSL, TLS исходного сайта или адреса интерфейса. Проверьте сертификаты, маршрут и часы сервера.')
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        sys.exit(f'Ошибка: {error}')
