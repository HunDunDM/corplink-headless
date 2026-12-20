#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"

grep -Fq 'startsecs=1800' "$repo_root/scripts/install_service.sh"
grep -Fq 'startretries=5' "$repo_root/scripts/install_service.sh"
grep -Fq 'autorestart=unexpected' "$repo_root/scripts/install_service.sh"
grep -Fq 'exitcodes=0,1' "$repo_root/scripts/install_service.sh"
grep -Fq 'priority=1' "$repo_root/scripts/install_service.sh"
grep -Fq 'priority=2' "$repo_root/scripts/install_service.sh"
grep -Fq 'command=/usr/local/bin/wait-for-dns.sh' "$repo_root/scripts/install_service.sh"
grep -Fq '/dev/tcp/127.0.0.1/1053' "$repo_root/scripts/install_service.sh"
grep -Fq '[[ -d /sys/class/net/utun ]] || continue' "$repo_root/scripts/install_service.sh"
grep -Fq '[[ "\$mtu" =~ ^[0-9]+$ ]] || continue' "$repo_root/scripts/install_service.sh"
grep -Fq 'default_interface="$(ip route show default | awk' "$repo_root/scripts/startup.sh"
grep -Fq 'OUTPUT -o "${default_interface}" -p udp --dport 53 -j REDIRECT --to-ports 1053' "$repo_root/scripts/startup.sh"
grep -Fq 'OUTPUT -o "${default_interface}" -p tcp --dport 53 -j REDIRECT --to-ports 1053' "$repo_root/scripts/startup.sh"
test ! -e "$repo_root/scripts/fixdns.sh"
test ! -e "$repo_root/tests/fixdns.sh"
if grep -Fq 'fixdns' "$repo_root/Dockerfile" "$repo_root/scripts/install_service.sh"; then
    echo 'fixdns must not be installed' >&2
    exit 1
fi
grep -Fq 'nserver 127.0.0.1' "$repo_root/scripts/3proxy.cfg"
grep -Fq 'nscache 65536' "$repo_root/scripts/3proxy.cfg"

echo 'Runtime recovery, DNS lifecycle and proxy DNS configuration are present.'
