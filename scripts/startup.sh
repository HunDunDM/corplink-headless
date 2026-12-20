#!/usr/bin/env sh
#
# Modified from https://github.com/sleepymole/docker-corplink

if [ -z "${CONTAINER:-}" ]; then
    echo "CONTAINER=1 is not set"
    exit 1
fi

set -e

prepare_chain() {
    table=$1
    chain=$2
    if iptables -t "$table" -L "$chain" >/dev/null 2>&1; then
        iptables -t "$table" -F "$chain"
    else
        iptables -t "$table" -N "$chain"
    fi
}

ensure_nat_jump() {
    parent=$1
    chain=$2
    if ! iptables -t nat -C "$parent" -j "$chain" >/dev/null 2>&1; then
        iptables -t nat -A "$parent" -j "$chain"
    fi
}

ensure_filter_jump() {
    parent=$1
    chain=$2
    if ! iptables -t filter -C "$parent" -j "$chain" >/dev/null 2>&1; then
        iptables -t filter -I "$parent" 1 -j "$chain"
    fi
}

# Keep ordinary DNS leaving the physical container interface on the local DoT
# proxy. The VPN client's split-DNS listener uses loopback and enterprise DNS
# uses utun, so DNS already leaving through utun is left untouched. This also
# keeps host-specific resolver behavior outside the container boundary. DNAT
# targets the physical address instead of loopback because the VPN DNS socket
# does not accept a loopback return path.
physical_default_route="$(ip -4 route show default | awk 'NR == 1 {print}')"
if [ -z "${physical_default_route}" ]; then
    echo 'Could not determine the physical default route' >&2
    exit 1
fi
export CORPLINK_PHYSICAL_DEFAULT="${physical_default_route}"

default_interface="$(printf '%s\n' "$physical_default_route" | awk '{for (i=1; i<NF; i++) if ($i=="dev") {print $(i+1); exit}}')"
if [ -z "${default_interface}" ]; then
    echo 'Could not determine the container default network interface' >&2
    exit 1
fi
default_address="$(ip -4 -o addr show dev "${default_interface}" scope global | awk 'NR == 1 {split($4, address, "/"); print address[1]}')"
if [ -z "${default_address}" ]; then
    echo "Could not determine the IPv4 address of ${default_interface}" >&2
    exit 1
fi

# Keep the project's DNS rules isolated from rules installed by other
# components in the container.
prepare_chain nat CORPLINK_DNS
for protocol in udp tcp; do
    iptables -t nat -A CORPLINK_DNS -o "${default_interface}" -p "$protocol" --dport 53 -j DNAT --to-destination "${default_address}:1053"
done
ensure_nat_jump OUTPUT CORPLINK_DNS

# The DNS proxy listens on all IPv4 addresses so DNAT can target the physical
# address. Only packets re-entering from loopback are allowed to reach it.
prepare_chain filter CORPLINK_DNS
for protocol in udp tcp; do
    iptables -t filter -A CORPLINK_DNS -p "$protocol" --dport 1053 ! -i lo -j REJECT
done
ensure_filter_jump INPUT CORPLINK_DNS

exec supervisord -n -c /etc/supervisor/supervisord.conf
