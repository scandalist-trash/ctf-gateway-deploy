import os
import shutil
import subprocess
import tempfile
from pathlib import Path


PUBLISH = {
    'proxy': ('proxy.crt', 'proxy.key', 'origin-ca.crt'),
    'origin': ('origin.crt', 'origin.key', 'origin-ca.crt'),
    'viewer': ('inspect-ca.crt',),
    'radius': (
        'access-ca.crt', 'radius.crt', 'radius.key', 'player.crt', 'player.key',
        'foreign-player.crt', 'foreign-player.key',
    ),
}


def openssl(*args):
    subprocess.run(['openssl', *args], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


def ca(path, basename, name):
    openssl('req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1',
            '-nodes', '-days', '90', '-subj', f'/CN={name}',
            '-addext', 'basicConstraints=critical,CA:TRUE,pathlen:0',
            '-addext', 'keyUsage=critical,keyCertSign,cRLSign',
            '-keyout', str(path / f'{basename}.key'), '-out', str(path / f'{basename}.crt'))


def leaf(path, basename, name, issuer, purpose, dns_name=None):
    key = path / f'{basename}.key'
    request = path / f'{basename}.csr'
    ext = path / f'{basename}.ext'
    ext.write_text('basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n'
                   f'extendedKeyUsage={purpose}\n' +
                   (f'subjectAltName=DNS:{dns_name}\n' if dns_name else ''), encoding='ascii')
    openssl('req', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes',
            '-subj', f'/CN={name}', '-keyout', str(key), '-out', str(request))
    openssl('x509', '-req', '-in', str(request), '-CA', str(path / f'{issuer}.crt'),
            '-CAkey', str(path / f'{issuer}.key'), '-CAcreateserial', '-days', '30',
            '-extfile', str(ext), '-out', str(path / f'{basename}.crt'))


def create_certificates():
    if all((Path('/keys') / section / name).is_file()
           for section, files in PUBLISH.items() for name in files):
        return
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp)
        ca(path, 'inspect-ca', 'CTF Demo Inspection CA')
        ca(path, 'origin-ca', 'CTF Demo Origin CA')
        ca(path, 'access-ca', 'CTF Demo Admission CA')
        ca(path, 'foreign-ca', 'Untrusted Demo CA')
        host = 'docs.ctf.test'
        leaf(path, 'proxy', host, 'inspect-ca', 'serverAuth', host)
        leaf(path, 'origin', host, 'origin-ca', 'serverAuth', host)
        leaf(path, 'radius', 'radius.ctf.test', 'access-ca', 'serverAuth', 'radius.ctf.test')
        leaf(path, 'player', 'player-demo', 'access-ca', 'clientAuth')
        leaf(path, 'foreign-player', 'foreign-player', 'foreign-ca', 'clientAuth')
        for section, files in PUBLISH.items():
            for name in files:
                target = Path('/keys') / section / name
                shutil.copyfile(path / name, target)
                target.chmod(0o600 if target.suffix == '.key' else 0o644)


def seed_policy():
    state = Path('/state')
    defaults = {
        'allow-hosts.txt': 'docs.ctf.test',
        'deny-hosts.txt': 'blocked.ctf.test',
        'allow-paths.txt': '^/guide/index[.]html$',
        'deny-paths.txt': '^/guide/private[.]html$',
    }
    for name, value in defaults.items():
        path = state / name
        if not path.exists():
            path.write_text(value + '\n', encoding='ascii')


if __name__ == '__main__':
    os.umask(0o022)
    create_certificates()
    seed_policy()
    print('Demo certificates and initial policy are ready.')
