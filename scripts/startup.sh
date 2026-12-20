#!/usr/bin/env sh
#
# Modified from https://github.com/sleepymole/docker-corplink

if [ -z "${CONTAINER:-}" ]; then
    echo "CONTAINER=1 is not set"
    exit 1
fi

set -e

prepare_nat_chain() {
    chain=$1
    if iptables -t nat -L "$chain" >/dev/null 2>&1; then
        iptables -t nat -F "$chain"
    else
        iptables -t nat -N "$chain"
    fi
}

ensure_nat_jump() {
    parent=$1
    chain=$2
    if ! iptables -t nat -C "$parent" -j "$chain" >/dev/null 2>&1; then
        iptables -t nat -A "$parent" -j "$chain"
    fi
}

# Keep public DNS leaving the physical container interface on the local DoT
# proxy. Feilian's split-DNS listener uses loopback and enterprise DNS uses
# utun, so DNS already leaving through utun is left untouched.
default_interface="$(ip route show default | awk 'NR == 1 {print $5}')"
if [ -z "${default_interface}" ]; then
    echo 'Could not determine the container default network interface' >&2
    exit 1
fi

# Keep the project's NAT rules isolated from rules installed by other
# components in the container. The chains are flushed on each startup so a
# restart cannot accumulate duplicate redirects or masquerade rules.
prepare_nat_chain CORPLINK_MASQ
iptables -t nat -A CORPLINK_MASQ -j MASQUERADE
ensure_nat_jump POSTROUTING CORPLINK_MASQ

prepare_nat_chain CORPLINK_DNS
for protocol in udp tcp; do
    iptables -t nat -A CORPLINK_DNS -o "${default_interface}" -p "$protocol" --dport 53 -j REDIRECT --to-ports 1053
done
ensure_nat_jump OUTPUT CORPLINK_DNS

if [ -f /etc/supervisord.conf ]; then
    exec /usr/bin/supervisord -n -c /etc/supervisord.conf
elif [ -f /etc/supervisor/supervisord.conf ]; then
    exec /usr/bin/supervisord -n -c /etc/supervisor/supervisord.conf
else
    exec /usr/bin/supervisord -n
fi
