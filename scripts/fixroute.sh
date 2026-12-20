#!/bin/bash
set -u

physical_default="${CORPLINK_PHYSICAL_DEFAULT:-$(ip -4 route show default | awk '$0 !~ / dev utun([[:space:]]|$)/ {print; exit}')}"
physical_interface="$(printf '%s\n' "$physical_default" | awk '{for (position = 1; position <= NF; position++) if ($position == "dev") {print $(position + 1); exit}}')"
physical_gateway="$(printf '%s\n' "$physical_default" | awk '{for (position = 1; position <= NF; position++) if ($position == "via") {print $(position + 1); exit}}')"
protected_config=/opt/Corplink/vpn.conf
mtu_file=/sys/class/net/utun/mtu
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
    [[ -r "$protected_config" ]] || return 1
    jq -sr '
        if length != 1 or (.[0].ProtectedRoute | type) != "array"
        then error("invalid ProtectedRoute") else .[0].ProtectedRoute[] end
        | select(.IPv6 != true)
        | if (.Network | test("^[0-9]+([.][0-9]+){3}$"))
             and (.Network | split(".") | all(tonumber <= 255))
             and (.Mask | type == "number" and . == floor and . >= 1 and . <= 32)
          then "\(.Network)/\(.Mask)" else error("invalid IPv4 route") end
    ' "$protected_config"
}

ensure_physical_routes() {
    [[ -n "$physical_interface" ]] || return
    local protected destination current
    local -a path=(dev "$physical_interface")
    if [[ -n "$physical_gateway" ]]; then
        path=(via "$physical_gateway" dev "$physical_interface")
    fi
    for destination in 223.5.5.5 8.8.8.8; do
        ip -4 route replace "$destination" "${path[@]}" || true
    done

    # A missing or partially written config must not purge working routes.
    protected=$(protected_routes) || return
    while read -r destination; do
        [[ -n "$destination" ]] || continue
        current=$(ip -4 route show exact "$destination" dev "$physical_interface")
        [[ -n "$current" ]] && continue
        ip -4 route replace "$destination" "${path[@]}" proto 242 || return
    done <<< "$protected"

    # iproute2 prints host routes without /32.
    while read -r destination _; do
        [[ "$destination" == */* ]] || destination="$destination/32"
        if ! grep -Fxq "$destination" <<< "$protected"; then
            ip -4 route del "$destination" dev "$physical_interface" proto 242 || true
        fi
    done < <(ip -4 route show dev "$physical_interface" proto 242)
}

vpn_routes_ready() {
    # Read ifindex and IPv4 prefixes together, even after initialization.
    local identity
    identity=$(ip -o -4 addr show dev utun 2>/dev/null |
        awk '$3 == "inet" {print $1, $4}' | LC_ALL=C sort)
    if [[ -z "$identity" ]] || [[ -z "$physical_interface" ]]; then
        reset_route_readiness
        return 1
    fi
    if [[ "$identity" != "$utun_identity" ]]; then
        reset_route_readiness
        utun_identity="$identity"
    fi
    dns_route=$(ip -4 route show 223.5.5.5)
    dns_route_get=$(ip -4 route get 223.5.5.5)
    if [[ "$dns_route" != *" dev $physical_interface"* ]] ||
        [[ "$dns_route_get" != *" dev $physical_interface"* ]]; then
        reset_route_readiness
        return 1
    fi
    [[ "$routes_initialized" == true ]] && return 0
    # Only explicit IPv4 routes indicate VPN routing progress. Ignore the
    # interface's automatic routes and the default installed by fixroute.
    current_snapshot=$(ip -4 route show table all dev utun |
        awk '$1 ~ /^[0-9]+[.]/ && $1 != "0.0.0.0/0" && !/ proto kernel( |$)/' |
        LC_ALL=C sort)
    if [[ -z "$current_snapshot" ]]; then
        reset_route_readiness
        return 1
    fi
    if [[ "$current_snapshot" != "$route_snapshot" ]]; then
        route_snapshot="$current_snapshot"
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
    if [[ -n "$physical_default" ]]; then
        current_default=$(ip -4 route show default | head -n 1)
        [[ "$current_default" = "$physical_default" ]] || ip -4 route replace $physical_default || true
    fi
}

configure_utun() {
    # The DNS route is our own physical bypass, not a VPN readiness signal.
    ensure_physical_routes
    if ! vpn_routes_ready; then
        restore_physical_default
        return
    fi

    # Lower the tunnel MTU to avoid SSH stalls during key exchange.
    mtu=$(cat "$mtu_file" 2>/dev/null || true)
    if [[ "$mtu" =~ ^[0-9]+$ ]] && [[ "$mtu" -ne 1200 ]]; then
        ip link set dev utun mtu 1200 || true
    fi
    current_default=$(ip -4 route show default | head -n 1)
    [[ "$current_default" == *" dev utun"* ]] || ip -4 route replace default dev utun || true
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
    while true; do
        configure_utun
        sleep 10
    done
fi
