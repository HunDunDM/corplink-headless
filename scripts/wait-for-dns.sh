#!/bin/bash
# The subshell closes the socket on exit. A separate close would mask a failed open.
for attempt in {1..300}; do
    if (exec 3<>/dev/tcp/127.0.0.1/1053) 2>/dev/null; then
        exec /opt/Corplink/corplink-service
    fi
    sleep 0.1
done
echo 'DNS-over-TLS proxy did not become ready within 30 seconds' >&2
exit 1
