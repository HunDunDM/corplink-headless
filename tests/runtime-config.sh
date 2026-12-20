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
grep -Fq 'for attempt in {1..300}' "$repo_root/scripts/install_service.sh"
grep -Fq 'within 30 seconds' "$repo_root/scripts/install_service.sh"
grep -Fq '[[ -d /sys/class/net/utun ]] || return 1' "$repo_root/scripts/install_service.sh"
grep -Fq 'if [[ "\$mtu" =~ ^[0-9]+$ ]] && [[ "\$mtu" -ne 1200 ]]; then' "$repo_root/scripts/install_service.sh"
grep -Fq 'physical_default="\$(ip -4 route show default | head -n 1)"' "$repo_root/scripts/install_service.sh"
grep -Fq 'ip -4 route replace default dev utun' "$repo_root/scripts/install_service.sh"
grep -Fq 'ip -4 route replace \$physical_default' "$repo_root/scripts/install_service.sh"
grep -Fq 'mtu=\$(cat /sys/class/net/utun/mtu' "$repo_root/scripts/install_service.sh"
grep -Fq 'ifconfig utun mtu 1200' "$repo_root/scripts/install_service.sh"
grep -Fq 'sleep 10' "$repo_root/scripts/install_service.sh"
if grep -Fq 'fixsshmtu' "$repo_root/scripts/install_service.sh"; then
    echo 'fixsshmtu must be merged into fixroute' >&2
    exit 1
fi
if grep -Eq '185\.199\.108\.0/22|192\.30\.252\.0/22|140\.82\.112\.0/20|143\.55\.64\.0/20' "$repo_root/scripts/install_service.sh"; then
    echo 'fixroute must not install hardcoded public network routes' >&2
    exit 1
fi
grep -Fq 'default_interface="$(ip route show default | awk' "$repo_root/scripts/startup.sh"
grep -Fq 'for protocol in udp tcp' "$repo_root/scripts/startup.sh"
grep -Fq 'CORPLINK_DNS -o "${default_interface}" -p "$protocol" --dport 53 -j REDIRECT --to-ports 1053' "$repo_root/scripts/startup.sh"
test ! -e "$repo_root/scripts/fixdns.sh"
test ! -e "$repo_root/tests/fixdns.sh"
if grep -Fq 'fixdns' "$repo_root/Dockerfile" "$repo_root/scripts/install_service.sh"; then
    echo 'fixdns must not be installed' >&2
    exit 1
fi
grep -Fq 'nserver 127.0.0.1' "$repo_root/scripts/3proxy.cfg"
grep -Fq 'nscache 65536' "$repo_root/scripts/3proxy.cfg"
grep -Fq 'prepare_nat_chain CORPLINK_MASQ' "$repo_root/scripts/startup.sh"
grep -Fq 'prepare_nat_chain CORPLINK_DNS' "$repo_root/scripts/startup.sh"
if grep -Eq 'iptables -t nat -F[[:space:]]*$' "$repo_root/scripts/startup.sh"; then
    echo 'startup.sh must not flush the complete NAT table' >&2
    exit 1
fi

echo 'Runtime recovery, DNS lifecycle and proxy DNS configuration are present.'
