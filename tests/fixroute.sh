#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-fixroute-test.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

# Extract the script exactly as install_service.sh writes it. The generated
# heredoc escapes dollar signs for the outer script, so remove only those
# escaping backslashes before executing the result.
awk '
    /^    cat <<EOF >\/usr\/local\/bin\/fixroute\.sh$/ { inside = 1; next }
    inside && /^EOF$/ { exit }
    inside { sub(/^    /, ""); print }
' "$repo_root/scripts/install_service.sh" |
    sed -e 's/\\\$/\$/g' \
        -e "s#/sys/class/net/utun#$test_dir/sys/class/net/utun#g" \
        -e "s#/opt/Corplink#$test_dir/Corplink#g" >"$test_dir/fixroute.sh"
# Bound the production loop for this deterministic state-machine test.
sed -i.bak 's/^while true; do$/for test_iteration in 1 2 3 4 5 6; do/' "$test_dir/fixroute.sh"
rm -f "$test_dir/fixroute.sh.bak"
chmod +x "$test_dir/fixroute.sh"
bash -n "$test_dir/fixroute.sh"

mkdir -p "$test_dir/bin" "$test_dir/sys/class/net/utun" "$test_dir/Corplink"
printf '1400\n' >"$test_dir/sys/class/net/utun/mtu"
printf '0\n' >"$test_dir/cycle"
printf 'physical\n' >"$test_dir/default"
cat >"$test_dir/Corplink/vpn.conf" <<'EOF'
{"ProtectedRoute":[{"Network":"120.92.20.16","Mask":32,"IPv6":false},{"Network":"120.92.20.26","Mask":32,"IPv6":false}]}
EOF

cat >"$test_dir/bin/ip" <<'SH'
#!/bin/sh
set -eu
cycle=$(cat "$TEST_DIR/cycle")
printf 'cycle=%s ip %s\n' "$cycle" "$*" >>"$CALL_LOG"

case "$*" in
    '-4 addr show dev utun')
        printf '    inet 100.64.0.2/32 scope global utun\n'
        ;;
    '-4 route show 223.5.5.5')
        if [ "$cycle" -ge 5 ]; then
            exit 0
        fi
        printf '223.5.5.5 via 192.0.2.1 dev eth0\n'
        ;;
    '-4 route get 223.5.5.5')
        printf '223.5.5.5 via 192.0.2.1 dev eth0 src 192.0.2.2\n'
        ;;
    '-4 route show table all dev utun')
        if [ "${EMPTY_SNAPSHOT:-0}" = 1 ] && [ "$cycle" -eq 1 ]; then
            exit 0
        fi
        if [ "$cycle" -le 1 ]; then
            printf '10.20.0.0/16 dev utun\n'
        else
            printf '10.20.0.0/16 dev utun\n10.30.0.0/16 dev utun\n'
        fi
        ;;
    '-4 route show default')
        case $(cat "$TEST_DIR/default") in
            physical) printf 'default via 192.0.2.1 dev eth0\n' ;;
            utun) printf 'default dev utun\n' ;;
        esac
        ;;
    '-4 route replace default dev utun')
        printf 'utun\n' >"$TEST_DIR/default"
        ;;
    '-4 route replace default via 192.0.2.1 dev eth0')
        printf 'physical\n' >"$TEST_DIR/default"
        ;;
    '-4 route replace 8.8.8.8 via 192.0.2.1 dev eth0')
        :
        ;;
    '-4 route replace 223.5.5.5 via 192.0.2.1 dev eth0')
        :
        ;;
    '-4 route replace 120.92.20.16/32 via 192.0.2.1 dev eth0'|'-4 route replace 120.92.20.26/32 via 192.0.2.1 dev eth0')
        :
        ;;
    *)
        echo "unexpected ip invocation: $*" >&2
        exit 1
        ;;
esac
SH

cat >"$test_dir/bin/ifconfig" <<'SH'
#!/bin/sh
set -eu
printf 'ifconfig %s\n' "$*" >>"$CALL_LOG"
SH

cat >"$test_dir/bin/sleep" <<'SH'
#!/bin/sh
set -eu
cycle=$(cat "$TEST_DIR/cycle")
cycle=$((cycle + 1))
printf '%s\n' "$cycle" >"$TEST_DIR/cycle"
SH
chmod +x "$test_dir/bin/ip" "$test_dir/bin/ifconfig" "$test_dir/bin/sleep"

run_fixroute() {
    : >"$test_dir/calls"
    printf '0\n' >"$test_dir/cycle"
    printf 'physical\n' >"$test_dir/default"
    PATH="$test_dir/bin:$PATH" TEST_DIR="$test_dir" CALL_LOG="$test_dir/calls" \
        EMPTY_SNAPSHOT="$1" CORPLINK_PHYSICAL_DEFAULT='default via 192.0.2.1 dev eth0' \
        "$test_dir/fixroute.sh" >"$test_dir/output" 2>&1
}

run_fixroute 0

# The first check has no DNS route, then two route snapshots change before two
# complete stable cycles allow the default route switch.
if grep -Eq '^cycle=[0123] ip -4 route replace default dev utun$' "$test_dir/calls"; then
    echo 'fixroute switched to utun before routes were stable' >&2
    exit 1
fi
grep -Eq '^cycle=4 ip -4 route replace default dev utun$' "$test_dir/calls"

# MTU setup must happen before the first default-route switch.
mtu_line=$(grep -n '^ifconfig utun mtu 1200$' "$test_dir/calls" | cut -d: -f1)
switch_line=$(grep -n '^cycle=4 ip -4 route replace default dev utun$' "$test_dir/calls" | cut -d: -f1)
[ "$mtu_line" -lt "$switch_line" ]
dot_line=$(grep -n '^cycle=0 ip -4 route replace 8\.8\.8\.8 via 192\.0\.2\.1 dev eth0$' "$test_dir/calls" | cut -d: -f1)
[ "$dot_line" -lt "$switch_line" ]
[ "$(grep -Ec '^cycle=[0-9]+ ip -4 route replace 8\.8\.8\.8 via 192\.0\.2\.1 dev eth0$' "$test_dir/calls")" -eq 6 ]
for protected in 120.92.20.16 120.92.20.26; do
    protected_line=$(grep -n "^cycle=0 ip -4 route replace ${protected}/32 via 192\\.0\\.2\\.1 dev eth0$" "$test_dir/calls" | cut -d: -f1)
    [ "$protected_line" -lt "$switch_line" ]
    [ "$(grep -Ec "^cycle=[0-9]+ ip -4 route replace ${protected}/32 via 192\\.0\\.2\\.1 dev eth0$" "$test_dir/calls")" -eq 6 ]
done

# Losing the DNS route restores the physical default and clears readiness.
grep -Eq '^cycle=5 ip -4 route replace default via 192\.0\.2\.1 dev eth0$' "$test_dir/calls"

# A DNS bypass route without any VPN route is also insufficient to switch the
# default route.
run_fixroute 1
if grep -Eq '^cycle=1 ip -4 route replace default dev utun$' "$test_dir/calls"; then
    echo 'fixroute switched to utun with an empty VPN route table' >&2
    exit 1
fi
grep -Eq '^cycle=4 ip -4 route replace default dev utun$' "$test_dir/calls"

echo 'fixroute waits for stable VPN routes, configures MTU before switching, and restores the physical route.'
