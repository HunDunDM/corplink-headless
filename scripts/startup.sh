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
    /usr/bin/supervisord -c /etc/supervisord.conf 2>/dev/null || true
elif [ -f /etc/supervisor/supervisord.conf ]; then
    /usr/bin/supervisord -c /etc/supervisor/supervisord.conf 2>/dev/null || true
else
    /usr/bin/supervisord 2>/dev/null || true
fi

while true; do
    sleep 86400
done
