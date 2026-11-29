#!/bin/bash
# Startup: runs as container root holding NET_ADMIN, loads the fence, then
# replaces itself with ttyd running as Claude's user with no capabilities
# and no_new_privs. Nothing privileged is left running afterwards.
set -euo pipefail

OPTIONS_FILE="/data/options.json"
APP_SLUG="ha_fenced_claude_code"   # keep in sync with slug in config.yaml
CLAUDE_USER="claude"
CLAUDE_HOME="/data/home"
BRIDGE="hassio"          # the Supervisor's Docker network, seen from the host
FENCE_ENV="/etc/fence.env"
INGRESS_PORT="28417"   # keep in sync with ingress_port in config.yaml
SESSION_NAME="claude"

log() { echo "[ha-fenced-claude-code] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# --- 1. Options --------------------------------------------------------------
ports=()
workdir="workspace"
if [ -s "${OPTIONS_FILE}" ]; then
    mapfile -t ports < <(jq -r '.allowed_localhost_ports // [] | .[] | tostring' "${OPTIONS_FILE}")
    workdir="$(jq -r '.working_directory // "workspace"' "${OPTIONS_FILE}")"
fi

# Working directory, relative to Claude's home; created by claude-session as
# Claude's user (not here as root, since Claude controls its home).
if ! [[ "${workdir}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*(/[A-Za-z0-9_][A-Za-z0-9._-]*)*$ ]] \
    || [[ "/${workdir}/" == */../* ]]; then
    die "invalid working_directory '${workdir}': use a path relative to /data/home, e.g. workspace or projects/my-repo"
fi

# --- 2. Claude's user and home ----------------------------------------------
id "${CLAUDE_USER}" >/dev/null 2>&1 || die "user ${CLAUDE_USER} missing from the image"
mkdir -p "${CLAUDE_HOME}"
# Claude may pass through /data to its home, but not list it.
chmod o+x,o-rw "$(dirname "${CLAUDE_HOME}")"
if [ "$(stat -c %U "${CLAUDE_HOME}")" != "${CLAUDE_USER}" ]; then
    chown -R "${CLAUDE_USER}:${CLAUDE_USER}" "${CLAUDE_HOME}"
fi
chmod 0700 "${CLAUDE_HOME}"
if [ ! -e "${CLAUDE_HOME}/.bashrc" ]; then
    cp /etc/skel/.bashrc "${CLAUDE_HOME}/.bashrc" 2>/dev/null || true
    cp /etc/skel/.profile "${CLAUDE_HOME}/.profile" 2>/dev/null || true
    chown "${CLAUDE_USER}:${CLAUDE_USER}" "${CLAUDE_HOME}/.bashrc" "${CLAUDE_HOME}/.profile" 2>/dev/null || true
fi

# --- 2b. Full app slug and firewall table name --------------------------------
# The Supervisor installs this app as "<repository>_<slug>", e.g.
# local_ha_fenced_claude_code for a local copy or <hash>_ha_fenced_claude_code
# from a repository, and mounts its data folder .../addons/data/<full slug>
# as /data. The firewall table is named after the full slug, so two installs
# on one host never replace each other's table. The container's hostname
# (the full slug with dashes) is the fallback.
full_slug=""
data_root="$(awk '$5 == "/data" {print $4; exit}' /proc/self/mountinfo)"
for candidate in "${data_root##*/}" "$(hostname | tr '-' '_')"; do
    if [[ "${candidate}" =~ ^[a-z0-9]+_${APP_SLUG}$ ]]; then
        full_slug="${candidate}"
        break
    fi
done
[ -n "${full_slug}" ] || die "cannot determine this app's full slug (data folder '${data_root:-none}', hostname '$(hostname)')"
FENCE_TABLE="fence_${full_slug}"
log "app ${full_slug}; firewall table inet ${FENCE_TABLE}"

# --- 3. Supervisor network ---------------------------------------------------
# Read the app network from the kernel's route for the hassio bridge, e.g.
#   172.30.32.0/23 dev hassio proto kernel scope link src 172.30.32.1
# The Supervisor puts the bridge (its gateway, where ingress reaches
# host-network apps) at the network's first address, itself at the second
# and its DNS server at the third. Anything else: refuse to start.
ip4_to_int() { local IFS=.; read -r a b c d <<<"$1"; echo $(( (a << 24) | (b << 16) | (c << 8) | d )); }
int_to_ip4() { echo "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"; }

mapfile -t routes4 < <(ip -4 route show dev "${BRIDGE}" proto kernel scope link 2>/dev/null)
[ "${#routes4[@]}" -eq 1 ] || die "expected one IPv4 route on ${BRIDGE}, found ${#routes4[@]}: ${routes4[*]:-none}"
read -r APP_NET4 _ <<<"${routes4[0]}"
INGRESS_ADDR="$(sed -nE 's/.* src ([0-9.]+).*/\1/p' <<<"${routes4[0]}")"
[[ "${APP_NET4}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || die "unexpected route on ${BRIDGE}: ${routes4[0]}"
net_int="$(ip4_to_int "${APP_NET4%/*}")"
prefix="${APP_NET4#*/}"
[ "${prefix}" -le 29 ] || die "app network ${APP_NET4} is too small"
[ "$(int_to_ip4 $((net_int + 1)))" = "${INGRESS_ADDR}" ] \
    || die "${BRIDGE} address ${INGRESS_ADDR:-none} is not the first address of ${APP_NET4}"
SUPERVISOR_ADDR="$(int_to_ip4 $((net_int + 2)))"
DNS_SERVER="$(int_to_ip4 $((net_int + 3)))"
# An address another app could have, for fence-check's probes.
EXAMPLE_APP_ADDR="$(int_to_ip4 $((net_int + 6)))"

APP_NET6="$(ip -6 route show dev "${BRIDGE}" proto kernel 2>/dev/null \
    | awk '$1 !~ /^fe80:/ && $1 ~ /\// {print $1; exit}')"
log "app network ${APP_NET4}${APP_NET6:+ and ${APP_NET6}}; ingress ${INGRESS_ADDR}; DNS ${DNS_SERVER}"

# Shared with fence-check so it tests the same addresses.
{
    echo "FENCE_APP_NET4=${APP_NET4}"
    echo "FENCE_APP_NET6=${APP_NET6}"
    echo "FENCE_INGRESS_ADDR=${INGRESS_ADDR}"
    echo "FENCE_SUPERVISOR_ADDR=${SUPERVISOR_ADDR}"
    echo "FENCE_EXAMPLE_APP_ADDR=${EXAMPLE_APP_ADDR}"
    echo "FENCE_DNS_SERVER=${DNS_SERVER}"
    echo "FENCE_TABLE=${FENCE_TABLE}"
    echo "FENCE_ALLOWED_PORTS=\"${ports[*]}\""
} > "${FENCE_ENV}"
chmod 0644 "${FENCE_ENV}"

# --- 4. DNS -------------------------------------------------------------------
# The fence only lets DNS through to the Supervisor's DNS server. If the host's
# resolv.conf points elsewhere (e.g. a loopback stub), point it there.
if ! grep -qE "^nameserver[[:space:]]+${DNS_SERVER//./\\.}([[:space:]]|$)" /etc/resolv.conf 2>/dev/null; then
    log "resolv.conf does not use ${DNS_SERVER}; rewriting it"
    printf 'nameserver %s\n' "${DNS_SERVER}" > /etc/resolv.conf
fi

# --- 5. Firewall --------------------------------------------------------------
FENCE_TABLE="${FENCE_TABLE}" FENCE_APP_NET4="${APP_NET4}" FENCE_APP_NET6="${APP_NET6}" \
    FENCE_DNS_SERVER="${DNS_SERVER}" FENCE_SUPERVISOR_ADDR="${SUPERVISOR_ADDR}" \
    FENCE_INGRESS_ADDR="${INGRESS_ADDR}" FENCE_INGRESS_PORT="${INGRESS_PORT}" \
    FENCE_BRIDGE="${BRIDGE}" \
    /usr/local/bin/fence-firewall.sh apply "${ports[@]}" \
    || die "could not load the fence; refusing to start"
log "ttyd will listen on ${INGRESS_ADDR}:${INGRESS_PORT}"

# Copying: the browser terminal copies what is selected with the mouse.
# Claude Code uses the mouse itself (its own selection ends up in tmux's
# buffer, since ttyd ignores OSC 52), so inside Claude a selection is made
# with Shift held, or Option on a Mac (macOptionClickForcesSelection).
# CLAUDE_CODE_DISABLE_MOUSE_CLICKS=1 keeps Claude's wheel scrolling.
# --- 6. Drop privileges and launch --------------------------------------------
log "dropping privileges and starting ttyd as ${CLAUDE_USER}"
exec setpriv \
    --reuid="${CLAUDE_USER}" --regid="${CLAUDE_USER}" --init-groups \
    --inh-caps=-all --ambient-caps=-all --bounding-set=-all \
    --no-new-privs \
    -- env -i \
        HOME="${CLAUDE_HOME}" USER="${CLAUDE_USER}" LOGNAME="${CLAUDE_USER}" \
        SHELL=/bin/bash PATH="${CLAUDE_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin" \
        CLAUDE_WORKDIR="${workdir}" \
        CLAUDE_CODE_DISABLE_MOUSE_CLICKS=1 CLAUDE_TMUX_SESSION="${SESSION_NAME}" \
        LANG=C.UTF-8 TERM=xterm-256color \
    /usr/local/bin/start-terminal \
    ttyd \
        --interface "${INGRESS_ADDR}" \
        --port "${INGRESS_PORT}" \
        --writable \
        --ping-interval 30 \
        --client-option titleFixed="Claude Code" \
        --client-option disableLeaveAlert=true \
        --client-option macOptionClickForcesSelection=true \
        tmux -f /etc/tmux.conf new-session -A -s "${SESSION_NAME}" -n claude /usr/local/bin/claude-session
