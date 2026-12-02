#!/bin/sh
set -eu

# Write the example value on every startup without printing it to the log.
umask 077
printf '%s\n' "$PRIVATE_EXAMPLE_VALUE" > /run/corplink-private-example
