#!/usr/bin/env bash
set -euo pipefail

corplink_dir=${CORPLINK_DIR:-/opt/Corplink}
resolv_conf=${RESOLV_CONF:-/etc/resolv.conf}
utun_dir=${UTUN_DIR:-/sys/class/net/utun}
interval=${FIXDNS_INTERVAL:-5}

set_public_dns() {
	printf -v desired '%s\n' \
		'nameserver 114.114.114.114' \
		'nameserver 1.1.1.1'
}

while true; do
	sleep "$interval"
	if [[ -f "$corplink_dir/vpn.conf" && -d "$utun_dir" ]]; then
		dns=$(jq -r '.DNS[0] // empty' "$corplink_dir/vpn.conf" 2>/dev/null)
		if [[ -n "$dns" ]]; then
			printf -v desired 'nameserver %s\nnameserver 114.114.114.114\nnameserver 1.1.1.1\n' "$dns"
		else
			set_public_dns
		fi
	else
		set_public_dns
	fi
	cmp -s <(printf '%s' "$desired") "$resolv_conf" && continue
	printf '%s' "$desired" >"$resolv_conf"
done
