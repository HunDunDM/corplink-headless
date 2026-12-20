#!/usr/bin/env bash
#
# Modified from https://github.com/sleepymole/docker-corplink

if [ -z "${CONTAINER:-}" ]; then
    echo "CONTAINER=1 is not set"
    exit 1
fi

set -euxo pipefail

readonly CORPLINK_DIR="/opt/Corplink"
readonly SUPERVISOR_CONF_DIR="/etc/supervisor/conf.d"

require_file() {
    local file="$1"
    if [ ! -f "${file}" ]; then
        echo "Required file not found: ${file}" >&2
        exit 1
    fi
}

install_runtime_dependencies() {
    [ "${SKIP_APT_INSTALL:-0}" = "1" ] && return

    local packages=(
        supervisor
        iptables
        iproute2
        net-tools
        iputils-ping
        ca-certificates
        # 3proxy runtime libraries
        libssl3t64
        libpcre2-8-0
    )
    local missing_packages=()
    local package

    for package in "${packages[@]}"; do
        if ! dpkg -s "${package}" >/dev/null 2>&1; then
            missing_packages+=("${package}")
        fi
    done

    [ "${#missing_packages[@]}" -eq 0 ] && return

    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends "${missing_packages[@]}"
    rm -rf /var/lib/apt/lists/*
}

install_runtime_artifacts() {
    # The Dockerfile copies corplink-headless, corplink-service and 3proxy in place.
    mkdir -p "${CORPLINK_DIR}"
    require_file /opt/3proxy/3proxy
}

write_supervisor_programs() {
	local script_dir
	script_dir="$(dirname "${BASH_SOURCE[0]}")"

    # Do not let corplink-service race the headless client's local DNS proxy.
    # A TCP connect is enough to verify that both the process and its listener
    # are ready, without adding another long-running service.
    cat <<'EOF' >/usr/local/bin/wait-for-dns.sh
#!/bin/bash
for attempt in {1..300}; do
    if (exec 3<>/dev/tcp/127.0.0.1/1053; exec 3>&-) 2>/dev/null; then
        exec /opt/Corplink/corplink-service
    fi
    sleep 0.1
done
echo 'DNS-over-TLS proxy did not become ready within 30 seconds' >&2
exit 1
EOF
    chmod +x /usr/local/bin/wait-for-dns.sh

    # corplink-headless
    mkdir -p /var/log/corplink-headless/
    cat <<EOF >"${SUPERVISOR_CONF_DIR}/corplink-headless.conf"
[program:corplink-headless]
command=/opt/Corplink/corplink-headless -serve-start
autostart=true
; Keep retrying short-lived failures, but let known sign-in failures stop cleanly.
startsecs=1800
startretries=5
autorestart=unexpected
exitcodes=0,1
stderr_logfile=/var/log/corplink-headless/stderr.log
stdout_logfile=/var/log/corplink-headless/stdout.log
priority=1
EOF

    # corplink-service starts after the headless client has opened its local
    # DNS proxy. This prevents the first service DNS request from racing the
    # listener startup.
    mkdir -p /var/log/corplink/
    cat <<EOF >"${SUPERVISOR_CONF_DIR}/corplink.conf"
[program:corplink]
command=/usr/local/bin/wait-for-dns.sh
autostart=true
autorestart=unexpected
exitcodes=0,1
stderr_logfile=/var/log/corplink/stderr.log
stdout_logfile=/var/log/corplink/stdout.log
priority=2
startsecs=3
startretries=5
EOF

    install -D -m 0644 "${script_dir}/3proxy.cfg" /etc/3proxy/3proxy.cfg
    cat <<EOF >"${SUPERVISOR_CONF_DIR}/3proxy.conf"
[program:3proxy]
command=/opt/3proxy/3proxy /etc/3proxy/3proxy.cfg
user=nobody
autostart=true
autorestart=true
stderr_logfile=/var/log/supervisor/3proxy.err
stdout_logfile=/var/log/supervisor/3proxy.log
EOF

    # Fix ssh stuck at debug1: expecting SSH2_MSG_KEX_DH_GEX_REPLY
    # See https://serverfault.com/a/670081
    cat <<EOF >/usr/local/bin/fixsshmtu.sh
#!/bin/bash
while true; do
  sleep 10
  [[ -d /sys/class/net/utun ]] || continue
  mtu=\$(cat /sys/class/net/utun/mtu 2>/dev/null)
  [[ "\$mtu" =~ ^[0-9]+$ ]] || continue
  [[ "\$mtu" -eq 1200 ]] && continue
  ifconfig utun mtu 1200
done
EOF
    chmod +x /usr/local/bin/fixsshmtu.sh
    mkdir -p /var/log/fixsshmtu/
    cat <<EOF >"${SUPERVISOR_CONF_DIR}/fixsshmtu.conf"
[program:fixsshmtu]
command=/usr/local/bin/fixsshmtu.sh
autostart=true
autorestart=true
stderr_logfile=/var/log/fixsshmtu/stderr.log
stdout_logfile=/var/log/fixsshmtu/stdout.log
EOF

    # Ensure the GitHub route uses the VPN interface.
    # See https://api.github.com/meta
    cat <<EOF >/usr/local/bin/fixroute.sh
#!/bin/bash
routes=(
    185.199.108.0/22
    192.30.252.0/22
    140.82.112.0/20
    143.55.64.0/20
)
while true; do
    sleep 5
    if [[ -d /sys/class/net/utun ]]; then
        for route in "\${routes[@]}"; do
            ip route show "\$route" dev utun | grep -q . && continue
            ip route add "\$route" dev utun
        done
    else
        for route in "\${routes[@]}"; do
            ip route del "\$route" dev utun 2>/dev/null || true
        done
    fi
done
EOF
    chmod +x /usr/local/bin/fixroute.sh
    mkdir -p /var/log/fixroute/
    cat <<EOF >"${SUPERVISOR_CONF_DIR}/fixroute.conf"
[program:fixroute]
command=/usr/local/bin/fixroute.sh
autostart=true
autorestart=true
stderr_logfile=/var/log/fixroute/stderr.log
stdout_logfile=/var/log/fixroute/stdout.log
EOF
}

install_runtime_dependencies
install_runtime_artifacts
write_supervisor_programs
