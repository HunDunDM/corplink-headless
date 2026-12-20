#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"

grep -Fq 'startsecs=1800' "$repo_root/scripts/install_service.sh"
grep -Fq 'startretries=5' "$repo_root/scripts/install_service.sh"
grep -Fq 'autorestart=unexpected' "$repo_root/scripts/install_service.sh"
grep -Fq 'exitcodes=0,1' "$repo_root/scripts/install_service.sh"
grep -Fq 'install -D -m 0755 "${script_dir}/fixdns.sh" /usr/local/bin/fixdns.sh' "$repo_root/scripts/install_service.sh"
grep -Fq 'if [[ -f "$corplink_dir/vpn.conf" && -d "$utun_dir" ]]; then' "$repo_root/scripts/fixdns.sh"
grep -Fq 'if [[ -n "$dns" ]]; then' "$repo_root/scripts/fixdns.sh"
grep -Fq "'nameserver 114.114.114.114'" "$repo_root/scripts/fixdns.sh"
grep -Fq 'nserver 127.0.0.1' "$repo_root/scripts/3proxy.cfg"
grep -Fq 'nscache 65536' "$repo_root/scripts/3proxy.cfg"

echo 'Runtime recovery, DNS lifecycle and proxy DNS configuration are present.'
