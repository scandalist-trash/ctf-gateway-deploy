import grp
import ipaddress
import json
import os
import re
import secrets
import shutil
import signal
import subprocess
import time
from pathlib import Path
from string import Template

SQUID_CONFIG = '/etc/squid/managed/squid.conf'


def configure_file(path, settings):
    """Keep package defaults for settings outside the local demo."""
    path = Path(path)
    lines = path.read_text().splitlines() if path.exists() else []
    lines = [line for line in lines if line.partition('=')[0] not in settings]
    lines.extend(f'{name}={value}' for name, value in settings.items())
    path.write_text('\n'.join(lines) + '\n')


def prepare_proxy_certs():
    runtime = Path('/run/ctf-pki')
    runtime.mkdir(exist_ok=True)
    group = grp.getgrnam('proxy').gr_gid
    os.chown(runtime, 0, group)
    runtime.chmod(0o750)
    for name in ('proxy.crt', 'proxy.key', 'origin-ca.crt'):
        path = runtime / name
        shutil.copyfile(Path('/pki') / name, path)
        os.chown(path, 0, group)
        path.chmod(0o640)


def write_private(path, value):
    fd = os.open(path, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w') as stream:
        os.fchmod(stream.fileno(), 0o600)
        stream.write(value + '\n')


def prepare_squid_config():
    target = Path(SQUID_CONFIG)
    if not os.environ.get('CTF_ORIGIN_HOST'):
        if not target.exists():
            shutil.copyfile('/app/ctf.conf', target)
        return

    host = os.environ['CTF_ORIGIN_HOST'].lower()
    label = r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?'
    if len(host) > 253 or not re.fullmatch(rf'{label}(?:\.{label})+', host):
        raise ValueError('CTF_ORIGIN_HOST must be an exact DNS hostname')
    try:
        ipaddress.ip_address(host)
    except ValueError:
        pass
    else:
        raise ValueError('CTF_ORIGIN_HOST must be a DNS hostname, not an IP address')
    player_network = ipaddress.IPv4Network(os.environ['CTF_PLAYER_CIDR'])
    if player_network.prefixlen < 8:
        raise ValueError('CTF_PLAYER_CIDR must be the player VLAN, not a wide network')
    origin_ip = ipaddress.IPv4Address(os.environ['CTF_ORIGIN_IP'])
    settings = {'origin': host, 'origin_ip': str(origin_ip), 'players': str(player_network)}
    manifest = target.with_name('deployment.json')
    if manifest.exists() and json.loads(manifest.read_text()) != settings:
        raise ValueError('Deployment addresses have changed. Use a fresh Compose project to preserve old policy.')
    state = Path('/state')
    (state / 'allow-hosts.txt').touch(exist_ok=True)
    allowed = state / 'allow-hosts.txt'
    if not target.exists():
        if not allowed.stat().st_size:
            allowed.write_text(host + '\n', encoding='ascii')
        denied = state / 'deny-hosts.txt'
        if not denied.exists():
            denied.write_text('blocked.invalid\n', encoding='ascii')
        template = Template(Path('/app/site.conf.template').read_text(encoding='ascii'))
        target.write_text(template.substitute(settings), encoding='ascii')
    manifest.write_text(json.dumps(settings) + '\n', encoding='ascii')


def configure_webmin():
    password = secrets.token_hex(10)
    digest = subprocess.run(['openssl', 'passwd', '-6', '-stdin'],
                            input=password + '\n', capture_output=True,
                            text=True, check=True).stdout.strip()
    write_private('/run/ctf-webmin-password', password)
    write_private('/etc/webmin/miniserv.users', f'ctf-demo:{digest}:0')
    write_private('/etc/webmin/webmin.acl', 'ctf-demo: squid')
    configure_file('/etc/webmin/miniserv.conf', {
        'port': '10000', 'listen': '', 'ssl': '0', 'ssl_redirect': '0',
        'no_pam': '1', 'pam_only': '0', 'userfile': '/etc/webmin/miniserv.users',
    })
    configure_file('/etc/webmin/squid/config', {
        'squid_conf': SQUID_CONFIG, 'squid_path': '/usr/sbin/squid-openssl',
        'squid_restart': f'/usr/sbin/squid-openssl -f {SQUID_CONFIG} -k reconfigure',
        'pid_file': '/run/squid.pid', 'log_dir': '/var/log/squid',
        'cache_dir': '/var/spool/squid',
    })
    other_pages = ('portsnets othercaches musage logging copts hprogs admopts proxyauth '
                   'miscopt cms rebuild calamaris delay headeracc refresh iptables '
                   'cachemgr authparam manual')
    restrictions = dict.fromkeys(other_pages.split(), '0')
    restrictions.update(actrl='1', restart='1', start='0', noconfig='1', root='/state')
    configure_file('/etc/webmin/squid/ctf-demo.acl', restrictions)


def main():
    prepare_squid_config()
    prepare_proxy_certs()
    configure_webmin()
    processes = [
        subprocess.Popen(['/usr/sbin/squid-openssl', '-f', SQUID_CONFIG, '-N', '-d', '1']),
        subprocess.Popen(['/usr/bin/perl', '/usr/share/webmin/miniserv.pl', '--nofork',
                          '/etc/webmin/miniserv.conf']),
    ]
    stopping = False

    def request_stop(_signum, _frame):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, request_stop)
    signal.signal(signal.SIGINT, request_stop)
    while not stopping and all(proc.poll() is None for proc in processes):
        time.sleep(0.2)
    code = 0 if stopping else next(proc.returncode for proc in processes if proc.poll() is not None) or 1
    for proc in processes:
        if proc.poll() is None:
            proc.terminate()
    for proc in processes:
        try:
            proc.wait(timeout=4)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    return code


if __name__ == '__main__':
    raise SystemExit(main())
