#!/bin/bash
# Load the app's fence: an nftables table in the host's network namespace.
# Outgoing: sockets created in this container's cgroup (and below it), root
# included, may reach DNS, the allowed host-loopback ports, the LAN and the
# internet (unicast only, within connection caps), but not the host itself,
# the Supervisor's app network, ports the host redirects to other apps, or
# broadcast/multicast. Incoming: only the Supervisor's ingress
# proxy may open the terminal. Every rule is commented in render() below.
#
# Usage: FENCE_TABLE=<name> fence-firewall.sh apply [PORT...]
#   FENCE_TABLE is unique per installed app (run.sh derives it from the
#   app's full slug), so two installs never replace each other's table.
#   PORTs are the host-loopback TCP ports the app may reach (e.g. ha-mcp).
#
# `socket cgroupv2 level N` compares the socket's cgroup ancestor at depth N
# with this container's cgroup id. Since Linux 6.12 (nft_socket "make
# cgroupsv2 matching work with namespaces"), N counts from the cgroup
# namespace root of the process that loads the rule, so level 0 is this
# container's own cgroup when loaded from inside it; every socket in it or
# below it matches, whichever process (docker exec included) creates it.
# Older kernels count from the host root, a depth not visible from inside
# the container. So each level from 0 up is tried until a probe datagram to
# a blocked address is dropped by the fence. A wrong level matches no socket
# at all (the cgroup id is unique), so trying it is harmless. If no level
# works, the app does not start.
set -euo pipefail

TABLE="${FENCE_TABLE:-}"
DNS_SERVER="${FENCE_DNS_SERVER:-172.30.32.3}"
APP_NET4="${FENCE_APP_NET4:-172.30.32.0/23}"
APP_NET6="${FENCE_APP_NET6:-fd0c:ac1e:2100::/48}"
# The terminal (ttyd) listens on INGRESS_ADDR:INGRESS_PORT; only the
# Supervisor's ingress proxy may connect to it, not other apps.
INGRESS_ADDR="${FENCE_INGRESS_ADDR:-172.30.32.1}"
INGRESS_PORT="${FENCE_INGRESS_PORT:-28417}"
SUPERVISOR_ADDR="${FENCE_SUPERVISOR_ADDR:-172.30.32.2}"
# The host interface of the Supervisor's app network.
BRIDGE="${FENCE_BRIDGE:-hassio}"
# Caps on the app's own connections, so it cannot exhaust the connection
# tracking table it shares with the host and every host-network app.
MAX_CONNS="${FENCE_MAX_CONNS:-1024}"
NEW_PER_SEC="${FENCE_NEW_PER_SEC:-100}"
PROBE_ADDR="127.0.0.1"
MAX_LEVEL="${FENCE_MAX_LEVEL:-12}"

log() { echo "[fence] $*" >&2; }

# This container's cgroup v2 path as seen by nft, relative to /sys/fs/cgroup.
# In a private cgroup namespace (Docker's default on cgroup v2) it is "/",
# i.e. /sys/fs/cgroup itself, which is the container's own cgroup.
cgroup_path() {
    local path
    path="$(sed -n 's/^0:://p' /proc/self/cgroup)"
    if [ -z "${path}" ]; then
        log "no cgroup v2 entry in /proc/self/cgroup; cgroup v2 is required"
        return 1
    fi
    if [ ! -d "/sys/fs/cgroup${path}" ]; then
        log "cgroup directory /sys/fs/cgroup${path} not found"
        return 1
    fi
    printf '%s' "${path}"
}

render() {
    local level="$1" path="$2"; shift 2
    local ports=("$@") port_set=""
    if [ "${#ports[@]}" -gt 0 ]; then
        port_set="$(IFS=,; echo "${ports[*]}")"
    fi
    # Each rule carries a short comment (shown by `nft list table`) saying
    # what it does and why. Order in `fence` matters: the first match wins;
    # exceptions first, then blocks, then the default for LAN and internet.
    cat <<EOF
table inet ${TABLE}
delete table inet ${TABLE}
table inet ${TABLE} {
    chain input {
        type filter hook input priority filter; policy accept;
        ip daddr ${INGRESS_ADDR} tcp dport ${INGRESS_PORT} ip saddr != ${SUPERVISOR_ADDR} socket cgroupv2 level ${level} "${path}" drop comment "terminal: only the Supervisor ingress proxy may connect (ttyd has no login); matches only while this app listens"
    }

    chain output {
        type filter hook output priority filter; policy accept;
        socket cgroupv2 level ${level} "${path}" jump fence comment "send only this app's sockets (root included) through the fence; all other traffic is untouched"
    }

    chain fence {
        ct state established,related accept comment "replies on connections already allowed (ingress, Remote Control, web); a blocked first packet never gets here"
        ct state new ct count over ${MAX_CONNS} jump blocked comment "at most ${MAX_CONNS} open connections: the conntrack table is shared with the host and other apps"
        ct state new limit rate over ${NEW_PER_SEC}/second burst $((NEW_PER_SEC * 2)) packets jump blocked comment "at most ${NEW_PER_SEC} new connections per second, for the same reason"
        ip daddr ${DNS_SERVER} udp dport 53 accept comment "DNS: the Supervisor DNS server, an exception to the app-network block below"
        ip daddr ${DNS_SERVER} tcp dport 53 accept comment "DNS over TCP, same server"
EOF
    if [ -n "${port_set}" ]; then
        cat <<EOF
        ip daddr 127.0.0.1 tcp dport { ${port_set} } accept comment "allowed host-loopback ports (e.g. ha-mcp), an exception to the host-address block below"
        ip6 daddr ::1 tcp dport { ${port_set} } accept comment "same allowed ports on IPv6 loopback"
EOF
    fi
    cat <<EOF
        fib daddr type { broadcast, multicast } jump blocked comment "broadcast and multicast: a copy reaches host services on 0.0.0.0 (e.g. HA discovery via mDNS/SSDP)"
        ip daddr { 255.255.255.255, 224.0.0.0/4 } jump blocked comment "backstop: limited broadcast and IPv4 multicast"
        ip6 daddr ff00::/8 jump blocked comment "backstop: IPv6 multicast (e.g. ff02::fb mDNS)"
        fib daddr type local jump blocked comment "any address of the host itself (loopback, LAN IP, docker0, hassio, IPv6), checked per packet"
        ct status dnat jump blocked comment "connections the host NAT redirected, e.g. ports other apps publish on the host LAN IP"
        oifname "${BRIDGE}" jump blocked comment "anything else on the Supervisor app network: Supervisor and other apps, incl. IPv6 link-local"
        ip daddr { 127.0.0.0/8, ${APP_NET4} } jump blocked comment "backstop by address: IPv4 loopback and app network (also catches NAT-redirected packets)"
        ip6 daddr { ::1, ${APP_NET6} } jump blocked comment "backstop by address: IPv6 loopback and app network"
        accept comment "everything else: other devices on the LAN (unicast) and the internet"
    }

    chain blocked {
        meta l4proto tcp reject with tcp reset comment "TCP: reset so tools fail at once with connection refused instead of hanging"
        drop comment "other protocols: drop, the send fails at once with EPERM (the startup probe relies on this)"
    }
}
EOF
}

# A UDP datagram dropped in the OUTPUT hook fails the send at once with
# EPERM ("Operation not permitted"); without the fence the send succeeds.
probe_blocked() {
    local port="$1" out
    out="$(timeout 3 bash -c "exec 3<>/dev/udp/${PROBE_ADDR}/${port} && echo probe >&3" 2>&1 || true)"
    [[ "${out}" == *"Operation not permitted"* ]]
}

pick_probe_port() {
    local p
    for p in 9 13 37 79 1; do
        if ! printf '%s\n' "$@" | grep -qx "${p}"; then
            echo "${p}"
            return 0
        fi
    done
    log "no free probe port"
    return 1
}

apply() {
    local ports=("$@") port path level probe_port
    if ! [[ "${TABLE}" =~ ^[a-z0-9_]{1,128}$ ]]; then
        log "FENCE_TABLE must be set to a name of [a-z0-9_]: '${TABLE}'"
        return 1
    fi
    local ip4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
    if ! [[ "${INGRESS_ADDR}" =~ ${ip4} && "${SUPERVISOR_ADDR}" =~ ${ip4} && "${DNS_SERVER}" =~ ${ip4} ]] \
        || ! [[ "${APP_NET4}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] \
        || ! [[ "${APP_NET6}" =~ ^[0-9a-fA-F:]+/[0-9]{1,3}$ ]] \
        || ! [[ "${INGRESS_PORT}" =~ ^[0-9]{1,5}$ ]] \
        || ! [[ "${BRIDGE}" =~ ^[a-zA-Z0-9_.-]{1,15}$ ]] \
        || ! [[ "${MAX_CONNS}" =~ ^[1-9][0-9]{0,6}$ && "${NEW_PER_SEC}" =~ ^[1-9][0-9]{0,5}$ ]]; then
        log "invalid network settings: ingress ${INGRESS_ADDR}:${INGRESS_PORT}, supervisor ${SUPERVISOR_ADDR}, dns ${DNS_SERVER}, nets ${APP_NET4} ${APP_NET6}, bridge ${BRIDGE}, caps ${MAX_CONNS}/${NEW_PER_SEC}"
        return 1
    fi
    for port in "${ports[@]}"; do
        if ! [[ "${port}" =~ ^[0-9]+$ ]] || [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
            log "invalid port: ${port}"
            return 1
        fi
    done
    path="$(cgroup_path)"
    probe_port="$(pick_probe_port "${ports[@]}")"

    if probe_blocked "${probe_port}"; then
        log "probe is already blocked before the fence loads; cannot verify the fence"
        return 1
    fi

    for level in $(seq 0 "${MAX_LEVEL}"); do
        if ! render "${level}" "${path}" "${ports[@]}" | nft -f - 2>/tmp/fence-nft.err; then
            log "nft failed at level ${level}: $(cat /tmp/fence-nft.err)"
            return 1
        fi
        if probe_blocked "${probe_port}"; then
            log "fence active: table inet ${TABLE}, cgroup '${path}' at level ${level}"
            log "allowed host-loopback ports: ${ports[*]:-none}"
            log "connection caps: ${MAX_CONNS} open, ${NEW_PER_SEC} new per second"
            return 0
        fi
    done

    nft delete table inet "${TABLE}" 2>/dev/null || true
    log "the fence did not match this container at any level 0-${MAX_LEVEL}"
    return 1
}

case "${1:-}" in
    apply) shift; apply "$@" ;;
    render) shift; render "$@" ;;
    *)
        cat >&2 <<EOF
usage: $0 apply [PORT...]               load and verify the fence
       $0 render LEVEL PATH [PORT...]   print the ruleset only
PORTs: allowed host-loopback TCP ports. Settings (environment variables, set
by run.sh): FENCE_TABLE (required), FENCE_APP_NET4, FENCE_APP_NET6,
FENCE_DNS_SERVER, FENCE_SUPERVISOR_ADDR, FENCE_INGRESS_ADDR,
FENCE_INGRESS_PORT, FENCE_BRIDGE, FENCE_MAX_CONNS, FENCE_NEW_PER_SEC,
FENCE_MAX_LEVEL. See the comments at the top of this file.
EOF
        exit 2 ;;
esac
