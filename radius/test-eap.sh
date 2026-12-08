#!/bin/sh
set -eu

export LC_ALL=C
mode=${1:-all}
case "$mode" in
    all|trusted|--json|--save) ;;
    *) printf 'Usage: ctf-test-eap [trusted|--json|--save]\n' >&2; exit 2 ;;
esac

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
secret=$(cat /run/ctf-radius/shared-secret)

check() {
    kind=$1
    config="$workdir/$kind.conf"
    log="$workdir/$kind.log"
    cat > "$config" <<EOF
network={
    key_mgmt=WPA-EAP
    eap=TLS
    identity="ctf-$kind"
    ca_cert="/pki/access-ca.crt"
    domain_match="radius.ctf.test"
EOF
    case "$kind" in
        trusted) printf '    client_cert="/pki/player.crt"\n    private_key="/pki/player.key"\n' >> "$config" ;;
        foreign) printf '    client_cert="/pki/foreign-player.crt"\n    private_key="/pki/foreign-player.key"\n' >> "$config" ;;
    esac
    printf '}\n' >> "$config"

    if eapol_test -c "$config" -a 127.0.0.1 -p 1812 -s "$secret" -t 6 > "$log" 2>&1; then
        if grep -Fq 'code=2 (Access-Accept)' "$log" && grep -qx SUCCESS "$log"; then
            printf 'accept'
        else
            printf 'unexpected'
        fi
    elif grep -Fq 'code=3 (Access-Reject)' "$log"; then
        printf 'reject'
    else
        printf 'no-verdict'
    fi
}

trusted=$(check trusted)
if [ "$mode" = trusted ]; then
    printf 'trusted: %s\n' "$trusted"
    [ "$trusted" = accept ]
    exit
fi

foreign=$(check foreign)
missing=$(check missing)
case "$mode" in
    --json|--save)
        json=$(printf '{"trusted":"%s","foreign":"%s","missing":"%s"}' "$trusted" "$foreign" "$missing")
        if [ "$mode" = --save ]; then
            path=$(mktemp /results/.radius.XXXXXX)
            printf '%s\n' "$json" > "$path"
            chmod 0644 "$path"
            mv "$path" /results/radius.json
        fi
        printf '%s\n' "$json"
        ;;
    *)
        printf 'trusted: %s\nforeign: %s\nmissing: %s\n' "$trusted" "$foreign" "$missing"
        ;;
esac

[ "$trusted" = accept ] && [ "$foreign" = reject ] && [ "$missing" = reject ]
