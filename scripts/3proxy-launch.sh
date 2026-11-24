#!/bin/sh
set -eu

# The Docker base uses an older glibc than the official 3proxy binary.
if [ -x /opt/3proxy/lib/loader ]; then
    exec /opt/3proxy/lib/loader --library-path /opt/3proxy/lib /opt/3proxy/3proxy "$@"
fi
exec /opt/3proxy/3proxy "$@"
