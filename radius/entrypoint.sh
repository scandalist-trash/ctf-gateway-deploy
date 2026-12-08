#!/bin/sh
set -eu

runtime=/run/ctf-radius
install -d -o freerad -g freerad -m 0750 "$runtime" /run/freeradius
install -o root -g freerad -m 0640 /pki/radius.key "$runtime/radius.key"
install -o root -g freerad -m 0640 /pki/radius.crt "$runtime/radius.crt"
install -o root -g freerad -m 0640 /pki/access-ca.crt "$runtime/access-ca.crt"

umask 077
secret=$(openssl rand -hex 32)
printf '%s\n' "$secret" > "$runtime/shared-secret"
cat > /etc/freeradius/3.0/clients.conf <<EOF
client ctf_test_client {
    ipaddr = 127.0.0.1
    secret = $secret
    require_message_authenticator = yes
}
EOF
chgrp freerad /etc/freeradius/3.0/clients.conf
chmod 0640 /etc/freeradius/3.0/clients.conf
umask 022

exec /usr/sbin/freeradius -f -l stdout
