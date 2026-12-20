#!/usr/bin/env sh
#
# Modified from https://github.com/sleepymole/docker-corplink

if [ -z "${CONTAINER:-}" ]; then
    echo "CONTAINER=1 is not set"
    exit 1
fi

set -e

iptables -t nat -F
iptables -t nat -A POSTROUTING -j MASQUERADE

# Keep all container-originated public DNS on the local DoT proxy. Feilian's
# split-DNS listener uses loopback and enterprise DNS uses utun, so only the
# physical default interface is redirected here.
default_interface="$(ip route show default | awk 'NR == 1 {print $5}')"
if [ -z "${default_interface}" ]; then
    echo 'Could not determine the container default network interface' >&2
    exit 1
fi
iptables -t nat -A OUTPUT -o "${default_interface}" -p udp --dport 53 -j REDIRECT --to-ports 1053
iptables -t nat -A OUTPUT -o "${default_interface}" -p tcp --dport 53 -j REDIRECT --to-ports 1053

if [ -f /etc/supervisord.conf ]; then
    exec /usr/bin/supervisord -n -c /etc/supervisord.conf
elif [ -f /etc/supervisor/supervisord.conf ]; then
    exec /usr/bin/supervisord -n -c /etc/supervisor/supervisord.conf
else
    exec /usr/bin/supervisord -n
fi
