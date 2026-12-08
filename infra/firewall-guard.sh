#!/usr/bin/env bash
set -euo pipefail

readonly table=ctf_squid_guard
readonly owner='ctf-site-gateway firewall-guard v1'

usage() {
    cat <<'EOF'
Usage:
  bash firewall-guard.sh --interface IFACE --listen-ip IPv4 --cidr VLAN_CIDR [--port PORT]
  sudo bash firewall-guard.sh --apply --interface IFACE --listen-ip IPv4 --cidr VLAN_CIDR [--port PORT]
  sudo bash firewall-guard.sh --remove

Without --apply, print the rules for inspection. PORT defaults to 3128.
Use the existing VLAN interface, host address, and published Squid port.
This only restricts inbound IPv4 access to that endpoint. Maintain player
egress policy, VLAN authentication, and Webmin isolation separately.
EOF
}

fail() {
    printf 'firewall-guard: %s\n' "$*" >&2
    exit 1
}

ipv4_number() {
    local address="$1" part value=0
    local -a octets
    [[ $address =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$address"
    for part in "${octets[@]}"; do
        (( 10#$part <= 255 )) || return 1
        value=$(( (value << 8) | 10#$part ))
    done
    printf '%u\n' "$value"
}

render_rules() {
    cat <<EOF
create table ip $table { comment "$owner"; }
add chain ip $table from_vlan { type filter hook forward priority -10; policy accept; }
add chain ip $table local_listener { type filter hook input priority -10; policy accept; }
add chain ip $table restrict_source
add rule ip $table from_vlan meta l4proto tcp ct direction original ct status dnat ct original ip daddr $listen_ip ct original proto-dst $port jump restrict_source
add rule ip $table local_listener ip daddr $listen_ip tcp dport $port jump restrict_source
add rule ip $table restrict_source iifname != "$iface" counter drop
add rule ip $table restrict_source ip saddr != $cidr counter drop
EOF
}

mode=print
iface=''
listen_ip=''
cidr=''
port=3128
use_options=0
while (( $# )); do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --apply|--remove)
            [[ $mode == print ]] || fail 'choose only one action'
            mode="${1#--}"
            shift
            ;;
        --interface|--listen-ip|--cidr|--port)
            (( $# >= 2 )) || fail "missing value for $1"
            use_options=1
            case "$1" in
                --interface) iface="$2" ;;
                --listen-ip) listen_ip="$2" ;;
                --cidr) cidr="$2" ;;
                --port) port="$2" ;;
            esac
            shift 2
            ;;
        *) fail "unknown argument: $1" ;;
    esac
done

if [[ $mode == remove ]]; then
    (( !use_options )) || fail '--remove takes no endpoint options'
else
    [[ $iface =~ ^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,14}$ ]] || fail 'invalid or missing interface'
    addr_num=$(ipv4_number "$listen_ip") || fail 'invalid or missing IPv4 address'
    [[ $cidr =~ ^([^/]+)/([89]|[12][0-9]|3[0-2])$ ]] || fail 'invalid VLAN CIDR (expected IPv4 /8 to /32)'
    cidr_address="${BASH_REMATCH[1]}"
    prefix_len="${BASH_REMATCH[2]}"
    cidr_num=$(ipv4_number "$cidr_address") || fail 'invalid VLAN CIDR address'
    mask=$(( (0xffffffff << (32 - prefix_len)) & 0xffffffff ))
    (( (cidr_num & mask) == cidr_num )) || fail 'CIDR must use its network address'
    (( (addr_num & mask) == cidr_num )) || fail 'listen IP is outside the permitted VLAN subnet'
    [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )) || fail 'invalid TCP port'
fi

if [[ $mode == print ]]; then
    render_rules
    exit 0
fi

(( EUID == 0 )) || fail "root is required for --$mode"
for command in nft flock; do
    command -v "$command" >/dev/null || fail "missing command: $command"
done

# Serialize apply/remove for this one managed table. Do not edit the main ruleset.
exec 9>/run/lock/ctf-squid-firewall-guard.lock
flock -x 9
tables=$(nft list tables ip) || fail 'cannot read the host nftables table list'
exists=0
if grep -Fxq "table ip $table" <<< "$tables"; then
    existing=$(nft list table ip "$table") || fail "cannot read existing table $table"
    grep -Fq "comment \"$owner\"" <<< "$existing" || fail "table $table is not managed by this helper"
    exists=1
fi

if [[ $mode == remove ]]; then
    if (( exists )); then
        nft delete table ip "$table"
    fi
    printf 'Firewall guard table is absent.\n'
    exit 0
fi

command -v ip >/dev/null || fail 'missing command: ip'
addresses=$(ip -o -4 address show dev "$iface") || fail "interface $iface does not exist"
if ! awk -v address="$listen_ip/" '$3 == "inet" && index($4, address) == 1 { found=1 } END { exit !found }' <<< "$addresses"; then
    fail "$listen_ip is not assigned to $iface"
fi

# Install atomically, deleting only the table validated above if it existed.
rules=$(if (( exists )); then printf 'delete table ip %s\n' "$table"; fi; render_rules)
printf '%s\n' "$rules" | nft -c -f -
printf '%s\n' "$rules" | nft -f -
printf 'Firewall guard applied to %s:%s via %s.\n' "$listen_ip" "$port" "$iface"
