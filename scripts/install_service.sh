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
        jq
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

    # Keep the VPN client's split routes intact while sending all other
    # container traffic through its utun interface. Host-side traffic
    # selection remains the responsibility of an external traffic-splitting
    # service. The original physical default route is restored as soon as
    # utun disappears. Also keep the tunnel MTU at 1200 to avoid SSH sessions
    # stalling during key exchange.
    # See https://serverfault.com/a/670081
    cat <<EOF >/usr/local/bin/fixroute.sh
#!/bin/bash
set -u

physical_default="\${CORPLINK_PHYSICAL_DEFAULT:-\$(ip -4 route show default | awk '\$0 !~ / dev utun([[:space:]]|$)/ {print; exit}')}"
physical_interface="\$(printf '%s\n' "\$physical_default" | awk '{for (position = 1; position <= NF; position++) if (\$position == "dev") {print \$(position + 1); exit}}')"
physical_gateway="\$(printf '%s\n' "\$physical_default" | awk '{for (position = 1; position <= NF; position++) if (\$position == "via") {print \$(position + 1); exit}}')"
utun_identity=''
route_snapshot=''
route_snapshot_stable=0
routes_initialized=false
required_stable_cycles=2

reset_route_readiness() {
    route_snapshot=''
    route_snapshot_stable=0
    routes_initialized=false
}

# Reserve protocol 242 for physical exceptions installed by fixroute.
protected_routes() {
    local protected_config=/opt/Corplink/vpn.conf
    [[ -r "\$protected_config" ]] || return 1
    jq -sr '
        if length != 1 or (.[0].ProtectedRoute | type) != "array"
        then error("invalid ProtectedRoute") else .[0].ProtectedRoute[] end
        | select(.IPv6 != true)
        | if (.Network | test("^[0-9]+([.][0-9]+){3}\$"))
             and (.Network | split(".") | all(tonumber <= 255))
             and (.Mask | type == "number" and . == floor and . >= 1 and . <= 32)
          then "\(.Network)/\(.Mask)" else error("invalid IPv4 route") end
    ' "\$protected_config"
}

ensure_physical_routes() {
    [[ -n "\$physical_interface" ]] || return
    local protected destination current
    local -a path=(dev "\$physical_interface")
    if [[ -n "\$physical_gateway" ]]; then
        path=(via "\$physical_gateway" dev "\$physical_interface")
    fi
    for destination in 223.5.5.5 8.8.8.8; do
        ip -4 route replace "\$destination" "\${path[@]}" || true
    done

    # A missing or partially written config must not purge working routes.
    protected=\$(protected_routes) || return
    while read -r destination; do
        [[ -n "\$destination" ]] || continue
        current=\$(ip -4 route show exact "\$destination" dev "\$physical_interface")
        [[ -n "\$current" ]] && continue
        ip -4 route replace "\$destination" "\${path[@]}" proto 242 || return
    done <<< "\$protected"

    # iproute2 prints host routes without /32.
    while read -r destination _; do
        [[ "\$destination" == */* ]] || destination="\$destination/32"
        if ! grep -Fxq "\$destination" <<< "\$protected"; then
            ip -4 route del "\$destination" dev "\$physical_interface" proto 242 || true
        fi
    done < <(ip -4 route show dev "\$physical_interface" proto 242)
}

vpn_routes_ready() {
    # Read ifindex and IPv4 prefixes together, even after initialization.
    local identity
    identity=\$(ip -o -4 addr show dev utun 2>/dev/null |
        awk '\$3 == "inet" {print \$1, \$4}' | LC_ALL=C sort)
    if [[ -z "\$identity" ]] || [[ -z "\$physical_interface" ]]; then
        reset_route_readiness
        return 1
    fi
    if [[ "\$identity" != "\$utun_identity" ]]; then
        reset_route_readiness
        utun_identity="\$identity"
    fi
    dns_route=\$(ip -4 route show 223.5.5.5)
    dns_route_get=\$(ip -4 route get 223.5.5.5)
    if [[ "\$dns_route" != *" dev \$physical_interface"* ]] ||
        [[ "\$dns_route_get" != *" dev \$physical_interface"* ]]; then
        reset_route_readiness
        return 1
    fi
    [[ "\$routes_initialized" == true ]] && return 0
    # Only explicit IPv4 routes indicate VPN routing progress. Ignore the
    # interface's automatic routes and the default installed by fixroute.
    current_snapshot=\$(ip -4 route show table all dev utun |
        awk '\$1 ~ /^[0-9]+[.]/ && \$1 != "0.0.0.0/0" && !/ proto kernel( |$)/' |
        LC_ALL=C sort)
    if [[ -z "\$current_snapshot" ]]; then
        reset_route_readiness
        return 1
    fi
    if [[ "\$current_snapshot" != "\$route_snapshot" ]]; then
        route_snapshot="\$current_snapshot"
        route_snapshot_stable=0
        return 1
    fi
    ((route_snapshot_stable += 1))
    if ((route_snapshot_stable < required_stable_cycles)); then
        return 1
    fi
    routes_initialized=true
}

restore_physical_default() {
    if [[ -n "\$physical_default" ]]; then
        current_default=\$(ip -4 route show default | head -n 1)
        [[ "\$current_default" = "\$physical_default" ]] || ip -4 route replace \$physical_default || true
    fi
}

configure_utun() {
    # The DNS route is our own physical bypass, not a VPN readiness signal.
    ensure_physical_routes
    if ! vpn_routes_ready; then
        restore_physical_default
        return
    fi

    mtu=\$(cat /sys/class/net/utun/mtu 2>/dev/null || true)
    if [[ "\$mtu" =~ ^[0-9]+$ ]] && [[ "\$mtu" -ne 1200 ]]; then
        ifconfig utun mtu 1200 || true
    fi
    current_default=\$(ip -4 route show default | head -n 1)
    [[ "\$current_default" == *" dev utun"* ]] || ip -4 route replace default dev utun || true
}

while true; do
    configure_utun
    sleep 10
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
