#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/corplink-fixdns-test.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
mkdir -p "$test_dir/corplink" "$test_dir/net/utun" "$test_dir/bin"

cat >"$test_dir/bin/jq" <<'SH'
#!/bin/sh
printf '%s\n' "${DNS_VALUE-}"
SH
chmod +x "$test_dir/bin/jq"

run_once() {
	PATH="$test_dir/bin:$PATH" \
	CORPLINK_DIR="$test_dir/corplink" \
	RESOLV_CONF="$test_dir/resolv.conf" \
	UTUN_DIR="$test_dir/net/utun" \
	FIXDNS_INTERVAL=0 \
	DNS_VALUE="${1-}" \
	bash "$repo_root/scripts/fixdns.sh" &
	pid=$!
	for _ in $(seq 1 50); do
		case "$2" in
			vpn) grep -Fq 'nameserver 10.2.100.3' "$test_dir/resolv.conf" && break ;;
			public) grep -Fq 'nameserver 114.114.114.114' "$test_dir/resolv.conf" && break ;;
		esac
		sleep 0.02
	done
	kill "$pid" 2>/dev/null || true
	wait "$pid" 2>/dev/null || true
}

printf '%s\n' '{"DNS":["10.2.100.3"]}' >"$test_dir/corplink/vpn.conf"
: >"$test_dir/resolv.conf"
run_once 10.2.100.3 vpn
grep -Fq 'nameserver 10.2.100.3' "$test_dir/resolv.conf"

printf '%s\n' '{"DNS":[]}' >"$test_dir/corplink/vpn.conf"
printf '%s\n' 'nameserver 10.2.100.3' >"$test_dir/resolv.conf"
run_once '' public
grep -Fq 'nameserver 114.114.114.114' "$test_dir/resolv.conf"
if grep -Fq 'nameserver 10.2.100.3' "$test_dir/resolv.conf"; then exit 1; fi

rm -rf "$test_dir/net/utun"
printf '%s\n' 'nameserver 10.2.100.3' >"$test_dir/resolv.conf"
run_once 10.2.100.3 public
grep -Fq 'nameserver 114.114.114.114' "$test_dir/resolv.conf"
if grep -Fq 'nameserver 10.2.100.3' "$test_dir/resolv.conf"; then exit 1; fi

echo 'fixdns switches between VPN and public DNS correctly.'
