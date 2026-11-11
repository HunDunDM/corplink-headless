#!/bin/sh
set -eu

# Validate the applied configuration before supervisord starts Privoxy.
/usr/sbin/privoxy --config-test /etc/privoxy/config
