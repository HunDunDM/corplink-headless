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

if [ -f /etc/supervisord.conf ]; then
    exec /usr/bin/supervisord -n -c /etc/supervisord.conf
elif [ -f /etc/supervisor/supervisord.conf ]; then
    exec /usr/bin/supervisord -n -c /etc/supervisor/supervisord.conf
else
    exec /usr/bin/supervisord -n
fi
