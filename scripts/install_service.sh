#!/usr/bin/env bash
#
# Modified from https://github.com/sleepymole/docker-corplink

# Keep this script reusable for both the container image and the Lima/macOS VM
# release bundle while preserving the existing docker guardrails.
if [ -z "${CONTAINER:-}" ] && [ "${CORPLINK_RUNTIME:-}" != "vm" ]; then
    echo "Neither CONTAINER=1 nor CORPLINK_RUNTIME=vm is set"
    exit 1
fi

set -euxo pipefail

readonly CORPLINK_DIR="/opt/Corplink"
readonly SUPERVISOR_CONF_DIR="/etc/supervisor/conf.d"
readonly SYSTEMD_UNIT_PATH="/etc/systemd/system/corplink-headless.service"
readonly RUNTIME_ENV_PATH="${CORPLINK_DIR}/runtime.env"
readonly STARTUP_TARGET="/startup.sh"

require_file() {
    local file="$1"
    if [ ! -f "${file}" ]; then
        echo "Required file not found: ${file}" >&2
        exit 1
    fi
}

shell_quote() {
    printf "%s" "$1" | sed "s/'/'\"'\"'/g"
}

ensure_hostname_resolution() {
    [ "${CORPLINK_RUNTIME:-}" = "vm" ] || return 0

    local host_name short_name
    host_name="$(hostname)"
    short_name="$(hostname -s)"
    if awk -v h1="${host_name}" -v h2="${short_name}" '
        {
            for (i = 2; i <= NF; i++) {
                if ($i == h1 || $i == h2) {
                    found = 1
                }
            }
        }
        END { exit found ? 0 : 1 }
    ' /etc/hosts; then
        return
    fi
    echo "127.0.1.1 ${host_name} ${short_name}" >>/etc/hosts
}

install_runtime_dependencies() {
    [ "${SKIP_APT_INSTALL:-0}" = "1" ] && return

    local packages=(
        supervisor
        jq
        iptables
        iproute2
        net-tools
        iputils-ping
        less
        ca-certificates
    )
    if [ "${CORPLINK_RUNTIME:-}" = "vm" ]; then
        packages+=(libssl3t64 libpcre2-8-0)
    fi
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
    mkdir -p "${CORPLINK_DIR}"

    if [ -n "${CORPLINK_HEADLESS_BIN:-}" ]; then
        require_file "${CORPLINK_HEADLESS_BIN}"
        install -m 0755 "${CORPLINK_HEADLESS_BIN}" "${CORPLINK_DIR}/corplink-headless"
    fi

    if [ -n "${CORPLINK_3PROXY_BIN:-}" ]; then
        require_file "${CORPLINK_3PROXY_BIN}"
        install -D -m 0755 "${CORPLINK_3PROXY_BIN}" /opt/3proxy/3proxy
    fi
    require_file /opt/3proxy/3proxy

    if [ -n "${CORPLINK_PACKAGE_DEB:-}" ]; then
        require_file "${CORPLINK_PACKAGE_DEB}"
        # Follow Dockerfile behavior: extract files from the official package.
        dpkg-deb -x "${CORPLINK_PACKAGE_DEB}" /
    fi

    if [ "${CORPLINK_RUNTIME:-}" = "vm" ]; then
        [ -x "${CORPLINK_DIR}/corplink-headless" ] || {
            echo "corplink-headless is required for vm runtime" >&2
            exit 1
        }
        [ -x "${CORPLINK_DIR}/corplink-service" ] || {
            echo "corplink-service was not found after installing the official package" >&2
            exit 1
        }
    fi
}

install_startup_script() {
    [ "${CORPLINK_RUNTIME:-}" = "vm" ] || return 0

    if [ -n "${CORPLINK_STARTUP_SCRIPT:-}" ]; then
        require_file "${CORPLINK_STARTUP_SCRIPT}"
        install -m 0755 "${CORPLINK_STARTUP_SCRIPT}" "${STARTUP_TARGET}"
        return
    fi

    [ -x "${STARTUP_TARGET}" ] || {
        echo "CORPLINK_STARTUP_SCRIPT is required for vm runtime when ${STARTUP_TARGET} is absent" >&2
        exit 1
    }
}

disable_conflicting_systemd_units() {
    [ "${CORPLINK_RUNTIME:-}" = "vm" ] || return 0
    command -v systemctl >/dev/null 2>&1 || return 0

    local unit
    for unit in privoxy.service supervisor.service; do
        # Disable legacy standalone services before supervisord starts.
        systemctl disable --now "${unit}" >/dev/null 2>&1 || true
        systemctl mask "${unit}" >/dev/null 2>&1 || true
    done
}

write_supervisor_programs() {
    # corplink-service
    mkdir -p /var/log/corplink/
    cat <<EOF >"${SUPERVISOR_CONF_DIR}/corplink.conf"
[program:corplink]
command=/opt/Corplink/corplink-service
autostart=true
autorestart=true
stderr_logfile=/var/log/corplink/stderr.log
stdout_logfile=/var/log/corplink/stdout.log
priority=1
startsecs=3
EOF

    # corplink-headless
    mkdir -p /var/log/corplink-headless/
    cat <<EOF >"${SUPERVISOR_CONF_DIR}/corplink-headless.conf"
[program:corplink-headless]
command=/opt/Corplink/corplink-headless
autostart=true
autorestart=true
stderr_logfile=/var/log/corplink-headless/stderr.log
stdout_logfile=/var/log/corplink-headless/stdout.log
priority=2
EOF

    # Replace legacy supervisor programs when provisioning an existing guest.
    rm -f "${SUPERVISOR_CONF_DIR}/privoxy.conf" "${SUPERVISOR_CONF_DIR}/socks5.conf"
    local script_dir
    script_dir="$(dirname "${BASH_SOURCE[0]}")"
    install -D -m 0755 "${script_dir}/3proxy-launch.sh" /opt/3proxy/launch.sh
    install -D -m 0644 "${script_dir}/3proxy.cfg" /etc/3proxy/3proxy.cfg
    if [ ! -e /etc/3proxy/http-routes.cfg ]; then
        install -m 0644 /dev/null /etc/3proxy/http-routes.cfg
    fi
    cat <<EOF >"${SUPERVISOR_CONF_DIR}/3proxy.conf"
[program:3proxy]
command=/opt/3proxy/launch.sh /etc/3proxy/3proxy.cfg
user=nobody
autostart=true
autorestart=true
stderr_logfile=/var/log/supervisor/3proxy.err
stdout_logfile=/var/log/supervisor/3proxy.log
EOF

    # Automatic fix dns
    cat <<EOF >/usr/local/bin/fixdns.sh
#!/bin/bash
set -x
while true; do
  sleep 5
    if [[ -f /opt/Corplink/vpn.conf ]]; then
        dns=\$(jq -r '.DNS[0] // empty' /opt/Corplink/vpn.conf 2>/dev/null)
        [[ -n "\$dns" ]] || continue
        printf -v resolv_conf 'nameserver %s\\nnameserver 114.114.114.114\\nnameserver 1.1.1.1\\n' "\$dns"
    else
        printf -v resolv_conf '%s\\n' \\
            'nameserver 114.114.114.114' \\
            'nameserver 1.1.1.1'
    fi
    cmp -s <(printf '%s' "\$resolv_conf") /etc/resolv.conf && continue
    printf '%s' "\$resolv_conf" >/etc/resolv.conf
done
EOF
    chmod +x /usr/local/bin/fixdns.sh
    mkdir -p /var/log/fixdns/
    cat <<EOF >"${SUPERVISOR_CONF_DIR}/fixdns.conf"
[program:fixdns]
command=/usr/local/bin/fixdns.sh
autostart=true
autorestart=true
stderr_logfile=/var/log/fixdns/stderr.log
stdout_logfile=/var/log/fixdns/stdout.log
EOF

    # Fix ssh stuck at debug1: expecting SSH2_MSG_KEX_DH_GEX_REPLY
    # See https://serverfault.com/a/670081
    cat <<EOF >/usr/local/bin/fixsshmtu.sh
#!/bin/bash
set -x
while true; do
  sleep 10
  mtu=\$(cat /sys/class/net/utun/mtu  2>/dev/null)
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
set -x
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

write_vm_runtime_files() {
    [ "${CORPLINK_RUNTIME:-}" = "vm" ] || return 0

    local escaped_company_code
    escaped_company_code="$(shell_quote "${COMPANY_CODE:-}")"

    cat <<EOF >"${RUNTIME_ENV_PATH}"
COMPANY_CODE='${escaped_company_code}'
CONTAINER=1
CORPLINK_RUNTIME=vm
EOF
    chmod 0600 "${RUNTIME_ENV_PATH}"

    cat <<'EOF' >"${SYSTEMD_UNIT_PATH}"
[Unit]
Description=Corplink headless runtime stack
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=-/opt/Corplink/runtime.env
WorkingDirectory=/opt/Corplink
ExecStart=/startup.sh
Restart=always
RestartSec=5
KillMode=control-group

[Install]
WantedBy=multi-user.target
EOF
}

enable_vm_runtime() {
    [ "${CORPLINK_RUNTIME:-}" = "vm" ] || return 0
    command -v systemctl >/dev/null 2>&1 || return 0

    systemctl daemon-reload
    systemctl enable corplink-headless.service >/dev/null
    systemctl restart corplink-headless.service
}

ensure_hostname_resolution
install_runtime_dependencies
install_runtime_artifacts
install_startup_script
disable_conflicting_systemd_units
write_supervisor_programs
write_vm_runtime_files
enable_vm_runtime
