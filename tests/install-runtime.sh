#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-install-test.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

cat > "$test_dir/uname" <<'SH'
#!/bin/sh
echo Darwin
SH

cat > "$test_dir/netstat" <<'SH'
#!/bin/sh
case "$*" in
    '-anv -p tcp')
        if [ "${socket_case:-}" = error ]; then exit 1; fi
        echo 'tcp6 0 0 *.53 *.* LISTEN 0 0 1 1 mDNSResponder:41'
        echo 'tcp4 0 0 127.0.0.1.51000 198.18.1.2.53 ESTABLISHED 0 0 1 1 client:42'
        echo 'tcp6 0 0 *.1053 *.* LISTEN 0 0 1 1 other:45'
        echo 'tcp4 0 0 192.0.2.2.2053 *.* LISTEN 0 0 1 1 other:45'
        if [ "${collision_protocol:-}" = tcp ]; then
            echo "tcp4 0 0 127.0.0.1.$collision_port *.* LISTEN 0 0 1 1 mihomo:43"
        fi
        ;;
    '-anv -p udp')
        echo 'udp6 0 0 *.53 *.* 0 0 1 1 mDNSResponder:41'
        echo 'udp4 0 0 127.0.0.1.2053 *.* 0 0 1 1 container-apiser:44'
        if [ "${collision_protocol:-}" = udp ]; then
            echo "udp46 0 0 *.$collision_port *.* 0 0 1 1 dnsmasq:46"
        fi
        ;;
    *) exit 90 ;;
esac
SH

cat > "$test_dir/brew" <<'SH'
#!/bin/sh
echo "brew $*" >> "$CALLS"
exit 1
SH

cat > "$test_dir/container" <<'SH'
#!/bin/sh
exit 90
SH
chmod +x "$test_dir/uname" "$test_dir/netstat" "$test_dir/brew" "$test_dir/container"

install() {
    CALLS="$test_dir/calls" PATH="$test_dir:$PATH" sh "$repo_root/scripts/install-runtime.sh" container
}

: > "$test_dir/calls"
for protocol in tcp udp; do
    for port in 53 1053 2053; do
        if collision_protocol="$protocol" collision_port="$port" install > "$test_dir/result" 2>&1; then exit 1; fi
        grep -Fq ".$port " "$test_dir/result"
    done
done
if socket_case=error install > "$test_dir/result" 2>&1; then exit 1; fi
grep -Fq 'Could not check local TCP and UDP ports 53, 1053, and 2053' "$test_dir/result"
[ ! -s "$test_dir/calls" ]

install > "$test_dir/result"
grep -Fq 'Found an existing Apple container installation' "$test_dir/result"
[ "$(cat "$test_dir/calls")" = 'brew list --formula container' ]
echo 'Apple installation checks for conflicting DNS listeners before using Homebrew.'
