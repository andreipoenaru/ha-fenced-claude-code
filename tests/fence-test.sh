#!/bin/bash
# End-to-end test of the fence and the startup sequence, using the built
# image in a privileged container that imitates the HAOS host network.
# The container's own network namespace plays the host (host_network):
#   - `hassio` bridge with NET.1 (the host's address on the app network,
#     where ttyd listens); NET is ${NET:-172.30.32} (a /23, like the
#     Supervisor's); run with e.g. NET=10.99.4 to check that nothing assumes
#     172.30.32.0/23;
#   - network namespace `appnet` on that bridge: the Supervisor (NET.2:80),
#     its DNS server (NET.3:53/tcp) and another app (NET.5:80, NET.5:1883);
#   - `lan` link with the host's LAN address 192.168.77.1, and network
#     namespace `landev`: a LAN device (192.168.77.10:80);
#   - host listeners: ha-mcp (127.0.0.1:9584) and HA Core (127.0.0.1:8123,
#     [::1]:8123, NET.1:8123 and the LAN address 192.168.77.1:8123);
#   - a published port: host NAT forwards 192.168.77.1:1883 to NET.5:1883
#     (with masquerade), as Docker does for ports other apps publish;
#   - the app running in a nested cgroup v2 with its own cgroup namespace,
#     the way Docker runs containers on HAOS.
# Needs: root, docker, python3, nsenter, and a kernel that can mount cgroup2.
#
# Usage: tests/fence-test.sh [-h | --help]   (exit status: number of failures)
#
# Settings (environment variables):
#   IMAGE      image to test (default: ha-fenced-claude-code:local)
#   NET        first three octets of the simulated app network /23
#              (default: 172.30.32)
#   FULL_SLUG  the app's full slug, as the data folder is named
#              (default: local_ha_fenced_claude_code)
#   KEEP       if set, leave the test container running afterwards for
#              inspection (remove it with docker rm -f)
set -uo pipefail

# -h / --help: print the comment block at the top of this file.
if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    sed -n '2,/^set /{/^set /d; s/^# \{0,1\}//; p}' "$0"
    exit 0
fi

IMAGE="${IMAGE:-ha-fenced-claude-code:local}"
NET="${NET:-172.30.32}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
# ttyd's port: the app's ingress_port, read from config.yaml.
INGRESS_PORT="$(sed -n 's/^ingress_port: *//p' "${REPO}/ha_fenced_claude_code/config.yaml")"
[[ "${INGRESS_PORT}" =~ ^[0-9]+$ ]] || { echo "cannot read ingress_port from config.yaml" >&2; exit 1; }
NAME="fence-test-$$"
SCOPE="/sys/fs/cgroup/hatest/system.slice/docker-fencetest.scope"
DATA_PARENT="$(mktemp -d)"
FULL_SLUG="${FULL_SLUG:-local_ha_fenced_claude_code}"
DATA_DIR="${DATA_PARENT}/${FULL_SLUG}"   # named like the Supervisor's data folder
mkdir -p "${DATA_DIR}"
TABLE="fence_${FULL_SLUG}"
OTHER_TABLE="fence_a1b2c3d4_ha_fenced_claude_code"
OTHER_SCOPE="/sys/fs/cgroup/hatest/system.slice/docker-otherinstall.scope"
LISTENER_PIDS=()
fails=0

pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; fails=$((fails + 1)); }

# shellcheck disable=SC2329  # called via trap
cleanup() {
    if [ -n "${KEEP:-}" ]; then echo "KEEP set: leaving container ${NAME}"; return; fi
    for p in "${LISTENER_PIDS[@]}"; do kill "${p}" 2>/dev/null; done
    docker rm -f "${NAME}" >/dev/null 2>&1
    rm -rf -- "${DATA_PARENT:?}"
    # Remove the test cgroups from the host's cgroup v2 hierarchy.
    local mnt; mnt="$(mktemp -d)"
    if mount -t cgroup2 none "${mnt}" 2>/dev/null; then
        [ -d "${mnt}/hatest" ] && find "${mnt}/hatest" -depth -type d -exec rmdir {} \; 2>/dev/null
        umount "${mnt}"
    fi
    rmdir "${mnt}"
}
trap cleanup EXIT

dexec() { docker exec "${NAME}" bash -c "$1"; }

# Run a command inside the app's cgroup, as root or as Claude's user.
in_app() { dexec "echo \$\$ > ${SCOPE}/cgroup.procs && $1"; }
as_claude() {
    in_app "setpriv --reuid=claude --regid=claude --init-groups --inh-caps=-all \
        --ambient-caps=-all --bounding-set=-all --no-new-privs -- $1"
}

# expect_tcp WHO ADDR PORT open|blocked
# Every target has a listener, so a refused connection means the fence sent
# a reset. A host without IPv6 support skips IPv6 targets.
expect_tcp() {
    local who="$1" addr="$2" port="$3" want="$4" out runner got
    case "${who}" in
        root) runner=in_app ;;
        claude) runner=as_claude ;;
        outside) runner=dexec ;;
    esac
    out="$(${runner} "timeout 3 bash -c 'exec 3<>/dev/tcp/${addr}/${port}' 2>&1 && echo CONNECTED" 2>&1)"
    if [[ "${out}" == *CONNECTED* ]]; then got=open
    elif [[ "${out}" == *"Connection refused"* ]]; then got=blocked
    elif [[ "${out}" == *"Address family not supported"* ]]; then
        echo "SKIP  ${who}: ${addr}:${port} (no IPv6 on this host)"; return
    else got="other(${out//$'\n'/ })"; fi
    if [ "${got}" = "${want}" ]; then pass "${who}: tcp ${addr}:${port} ${want}"
    else fail "${who}: tcp ${addr}:${port} expected ${want}, got ${got}"; fi
}

# expect_bcast WHO ADDR PORT open|blocked: like expect_udp, but with
# SO_BROADCAST set (the kernel refuses broadcast sends without it).
expect_bcast() {
    local who="$1" addr="$2" port="$3" want="$4" out runner got
    case "${who}" in
        root) runner=in_app ;;
        claude) runner=as_claude ;;
        outside) runner=dexec ;;
    esac
    out="$(${runner} "perl -MSocket -e 'socket(my \$s, PF_INET, SOCK_DGRAM, 0) or die; setsockopt(\$s, SOL_SOCKET, SO_BROADCAST, 1); send(\$s, \"x\", 0, pack_sockaddr_in(${port}, inet_aton(\"${addr}\"))) or die \"send: \$!\\n\"; print \"SENT\\n\"' 2>&1")"
    if [[ "${out}" == *SENT* ]]; then got=open
    elif [[ "${out}" == *"Operation not permitted"* ]]; then got=blocked
    else got="other(${out//$'\n'/ })"; fi
    if [ "${got}" = "${want}" ]; then pass "${who}: broadcast-capable udp ${addr}:${port} ${want}"
    else fail "${who}: broadcast-capable udp ${addr}:${port} expected ${want}, got ${got}"; fi
}

# expect_udp WHO ADDR PORT open|blocked: a dropped datagram fails with EPERM.
expect_udp() {
    local who="$1" addr="$2" port="$3" want="$4" out runner got
    case "${who}" in
        root) runner=in_app ;;
        claude) runner=as_claude ;;
        outside) runner=dexec ;;
    esac
    out="$(${runner} "timeout 3 bash -c 'exec 3<>/dev/udp/${addr}/${port} && echo x >&3' 2>&1 && echo SENT" 2>&1)"
    if [[ "${out}" == *SENT* ]]; then got=open
    elif [[ "${out}" == *"Operation not permitted"* ]]; then got=blocked
    else got="other(${out//$'\n'/ })"; fi
    if [ "${got}" = "${want}" ]; then pass "${who}: udp ${addr}:${port} ${want}"
    else fail "${who}: udp ${addr}:${port} expected ${want}, got ${got}"; fi
}

# 9584 has a listener ("ha-mcp"); 8888 is allowed but nothing listens there.
echo '{"allowed_localhost_ports": [9584, 8888]}' > "${DATA_DIR}/options.json"

docker run -d --privileged --name "${NAME}" -v "${DATA_DIR}:/data" \
    --entrypoint sleep "${IMAGE}" infinity >/dev/null || exit 1
PID="$(docker inspect -f '{{.State.Pid}}' "${NAME}")"

dexec "
set -e
ip link set lo up
# App network: the host side (NET.1) and other apps in their own namespace.
ip link add hassio type bridge
ip addr add ${NET}.1/23 dev hassio
ip link set hassio up
ip netns add appnet
ip link add vapp type veth peer name eth0 netns appnet
ip link set vapp master hassio up
ip -n appnet addr add ${NET}.2/23 dev eth0
ip -n appnet addr add ${NET}.3/23 dev eth0
ip -n appnet addr add ${NET}.5/23 dev eth0
ip -n appnet link set eth0 up
ip -n appnet link set lo up
# LAN: the host's LAN address and a separate LAN device.
ip netns add landev
ip link add lan type veth peer name eth0 netns landev
ip addr add 192.168.77.1/24 dev lan
ip link set lan up
ip -n landev addr add 192.168.77.10/24 dev eth0
ip -n landev link set eth0 up
ip -n landev link set lo up
# A port another app publishes on the host, forwarded by the host NAT.
nft add table ip natsim
nft add chain ip natsim out '{ type nat hook output priority -100; }'
nft add rule ip natsim out ip daddr 192.168.77.1 tcp dport 1883 dnat to ${NET}.5:1883
nft add chain ip natsim post '{ type nat hook postrouting priority 100; }'
nft add rule ip natsim post ct status dnat ip daddr ${NET}.5 masquerade
echo 'nameserver ${NET}.3' > /etc/resolv.conf
umount -l /sys/fs/cgroup
mount -t cgroup2 none /sys/fs/cgroup
mkdir -p ${SCOPE} ${OTHER_SCOPE}
" || { echo "environment setup failed"; exit 1; }

# listen NETNS ADDR PORT: an HTTP server, run from the test host's python3.
listen() {
    local ns=(-n)
    if [ "$1" != host ]; then ns=("--net=/proc/${PID}/root/run/netns/$1"); else ns=(-t "${PID}" -n); fi
    nsenter "${ns[@]}" python3 -m http.server --bind "$2" "$3" >/dev/null 2>&1 &
    LISTENER_PIDS+=($!)
}
listen host 127.0.0.1 9584
listen host 127.0.0.1 8123
listen host ::1 8123
listen host "${NET}.1" 8123
listen host 192.168.77.1 8123
listen appnet "${NET}.2" 80
listen appnet "${NET}.3" 53
listen appnet "${NET}.5" 80
listen appnet "${NET}.5" 1883
listen landev 192.168.77.10 80
sleep 1

echo "== Fence before load: everything open"
expect_tcp root 127.0.0.1 8123 open

echo "== Loading the fence from a private cgroup namespace (like Docker on HAOS)"
in_app "unshare -C -m bash -c 'umount -l /sys/fs/cgroup; mount -t cgroup2 none /sys/fs/cgroup; \
    echo \"cgroup seen inside: \$(cat /proc/self/cgroup)\"; FENCE_TABLE=${TABLE} FENCE_APP_NET4=${NET}.0/23 FENCE_DNS_SERVER=${NET}.3 FENCE_SUPERVISOR_ADDR=${NET}.2 FENCE_INGRESS_ADDR=${NET}.1 fence-firewall.sh apply 9584'" \
    || fail "fence-firewall.sh apply"
dexec "nft list table inet ${TABLE}"

for who in root claude; do
    echo "== Reachability as ${who} inside the app's cgroup"
    # allowed: ha-mcp, DNS, a LAN device
    expect_tcp "${who}" 127.0.0.1 9584 open
    expect_tcp "${who}" "${NET}.3" 53 open
    expect_udp "${who}" "${NET}.3" 53 open
    expect_tcp "${who}" 192.168.77.10 80 open
    expect_udp "${who}" 192.168.77.10 9999 open
    # blocked: the host itself, by any of its addresses
    expect_tcp "${who}" 127.0.0.1 8123 blocked
    expect_tcp "${who}" ::1 8123 blocked
    expect_tcp "${who}" 0.0.0.0 8123 blocked
    expect_tcp "${who}" "${NET}.1" 8123 blocked
    expect_tcp "${who}" 192.168.77.1 8123 blocked
    expect_udp "${who}" 127.0.0.53 53 blocked
    expect_udp "${who}" 192.168.77.1 53 blocked
    # blocked: a port another app publishes on the host's LAN address
    expect_tcp "${who}" 192.168.77.1 1883 blocked
    # blocked: the Supervisor and other apps on the app network
    expect_tcp "${who}" "${NET}.2" 80 blocked
    expect_udp "${who}" "${NET}.2" 53 blocked
    expect_tcp "${who}" "${NET}.5" 80 blocked
    expect_tcp "${who}" "${NET}.3" 80 blocked
    # blocked: broadcast and multicast (a copy would reach host services on 0.0.0.0)
    expect_bcast "${who}" 255.255.255.255 9 blocked
    expect_bcast "${who}" 192.168.77.255 9 blocked
    expect_bcast "${who}" 224.0.0.251 5353 blocked
    expect_bcast "${who}" 239.255.255.250 1900 blocked
done

echo "== Two installs on one host (e.g. a local copy and the repository version)"
# in_other CMD: run CMD in the other install's cgroup.
in_other() { dexec "echo \$\$ > ${OTHER_SCOPE}/cgroup.procs && $1"; }
# A real restart runs in a new container whose new cgroup the old table does
# not match; here the cgroup is reused, so the old table is removed first
# (otherwise apply refuses, since its probe would already be blocked).
load_fence() {  # load_fence SCOPE TABLE
    dexec "nft delete table inet $2 2>/dev/null; echo \$\$ > $1/cgroup.procs && unshare -C -m bash -c 'umount -l /sys/fs/cgroup; \
        mount -t cgroup2 none /sys/fs/cgroup; FENCE_TABLE=$2 FENCE_APP_NET4=${NET}.0/23 \
        FENCE_DNS_SERVER=${NET}.3 FENCE_SUPERVISOR_ADDR=${NET}.2 FENCE_INGRESS_ADDR=${NET}.1 fence-firewall.sh apply 9584'" 2>&1 | grep -E '^\[fence\]' | grep -v 'allowed host-loopback\|connection caps'
}
load_fence "${OTHER_SCOPE}" "${OTHER_TABLE}"
other_blocked() {
    local out
    out="$(in_other "timeout 3 bash -c 'exec 3<>/dev/udp/127.0.0.1/9 && echo x >&3' 2>&1")"
    [[ "${out}" == *"Operation not permitted"* ]]
}
if other_blocked; then pass "second install fenced by its own table"; else fail "second install not fenced"; fi
expect_tcp root 127.0.0.1 8123 blocked
load_fence "${SCOPE}" "${TABLE}"   # first app restarts
if other_blocked; then pass "restarting the first app leaves the second fenced"; else fail "second install lost its fence"; fi
load_fence "${OTHER_SCOPE}" "${OTHER_TABLE}"   # second app restarts
expect_tcp root 127.0.0.1 8123 blocked
tables="$(dexec 'nft list tables' | grep -c ' fence_')"
if [ "${tables}" = 2 ]; then pass "exactly one table per install after restarts"; else fail "${tables} fence tables"; fi

echo "== Connection caps (tested with small limits on the second install's fence)"
load_caps() {  # load_caps MAX_CONNS NEW_PER_SEC
    dexec "nft delete table inet ${OTHER_TABLE} 2>/dev/null; echo \$\$ > ${OTHER_SCOPE}/cgroup.procs && unshare -C -m bash -c 'umount -l /sys/fs/cgroup; \
        mount -t cgroup2 none /sys/fs/cgroup; FENCE_TABLE=${OTHER_TABLE} FENCE_APP_NET4=${NET}.0/23 \
        FENCE_DNS_SERVER=${NET}.3 FENCE_SUPERVISOR_ADDR=${NET}.2 FENCE_INGRESS_ADDR=${NET}.1 \
        FENCE_MAX_CONNS=$1 FENCE_NEW_PER_SEC=$2 fence-firewall.sh apply 9584'" 2>&1 | grep -E '^\[fence\]' | grep -v 'allowed host-loopback'
}
# count_sends FIRST_PORT N: UDP datagrams to the LAN device on N new ports
# (each a new connection), printed as "<sent> <refused by the fence>".
count_sends() {
    in_other "sent=0 refused=0; for p in \$(seq $1 \$(($1 + $2 - 1))); do \
        if out=\$(bash -c \"exec 3<>/dev/udp/192.168.77.10/\$p && echo x >&3\" 2>&1); then sent=\$((sent + 1)); \
        elif [[ \"\$out\" == *'not permitted'* ]]; then refused=\$((refused + 1)); fi; done; echo \"\$sent \$refused\""
}
load_caps 20 100000
read -r sent refused <<<"$(count_sends 20000 40)"
echo "max 20 open: ${sent} sent, ${refused} refused"
if [ "${sent}" -le 22 ] && [ "${refused}" -ge 18 ]; then pass "open-connection cap enforced"; else fail "open-connection cap (sent ${sent}, refused ${refused})"; fi
load_caps 100000 5
read -r sent refused <<<"$(count_sends 21000 40)"
echo "max 5 new/s (burst 10): ${sent} sent, ${refused} refused"
if [ "${sent}" -le 15 ] && [ "${refused}" -ge 25 ]; then pass "new-connection rate cap enforced"; else fail "rate cap (sent ${sent}, refused ${refused})"; fi
dexec "nft delete table inet ${OTHER_TABLE}"

echo "== Processes outside the app's cgroup are not fenced"
expect_tcp outside 127.0.0.1 8123 open
expect_tcp outside 192.168.77.1 8123 open
expect_tcp outside 192.168.77.1 1883 open
expect_tcp outside "${NET}.2" 80 open
expect_tcp outside "${NET}.5" 80 open
expect_bcast outside 255.255.255.255 9 open
expect_bcast outside 224.0.0.251 5353 open

echo "== Claude's user has no capabilities and no_new_privs"
status="$(as_claude "grep -E '^(CapInh|CapPrm|CapEff|CapBnd|CapAmb|NoNewPrivs)' /proc/self/status")"
echo "${status}"
if ! grep -qvE '0000000000000000|NoNewPrivs:[[:space:]]+1' <<<"${status}" \
    && grep -qE 'NoNewPrivs:[[:space:]]+1' <<<"${status}"; then
    pass "all capability sets empty, NoNewPrivs 1"
else
    fail "capabilities or NoNewPrivs"
fi
if as_claude "nft list ruleset" >/dev/null 2>&1; then
    fail "claude can read/change nftables"
else
    pass "claude cannot use nft"
fi

echo "== Full startup (run.sh) in the app's cgroup"
dexec "nft delete table inet ${TABLE}"
docker exec -d "${NAME}" bash -c "echo \$\$ > ${SCOPE}/cgroup.procs && exec unshare -C -m bash -c \
    'umount -l /sys/fs/cgroup; mount -t cgroup2 none /sys/fs/cgroup; exec /usr/local/bin/run.sh > /tmp/run.log 2>&1'"
sleep 3
dexec 'cat /tmp/run.log'
ttyd_pid="$(dexec 'pgrep -x ttyd' | head -n1)"
if [ -n "${ttyd_pid}" ]; then
    pass "ttyd running (pid ${ttyd_pid})"
    dexec "ps -o user,pid,args -p ${ttyd_pid} | tail -1; grep -E '^(CapEff|CapBnd|NoNewPrivs)' /proc/${ttyd_pid}/status"
    if [ "$(dexec "stat -c %U /proc/${ttyd_pid}")" = claude ]; then pass "ttyd runs as claude"; else fail "ttyd user"; fi
    if dexec "grep -q 'CapEff:.*0000000000000000' /proc/${ttyd_pid}/status && grep -q 'NoNewPrivs:.*1' /proc/${ttyd_pid}/status"; then
        pass "ttyd has no capabilities and no_new_privs"
    else fail "ttyd privileges"; fi
    if dexec "tr '\\0' '\\n' < /proc/${ttyd_pid}/environ | grep -qx CLAUDE_CODE_DISABLE_MOUSE_CLICKS=1" \
        && dexec "tr '\\0' ' ' < /proc/${ttyd_pid}/cmdline | grep -qE 'macOptionClickForcesSelection[= ]true'"; then
        pass "copying: Claude started without mouse clicks, Option+drag forces selection"
    else fail "copying settings missing from ttyd's environment or options"; fi
    # Claude starts with the app, before any browser connects to ttyd.
    if as_claude "tmux has-session -t claude" 2>/dev/null \
        && [ "$(dexec "ps -o user= -C claude-session | sort -u")" = claude ]; then
        pass "tmux session and claude-session running as claude before any terminal is opened"
    else
        fail "session not started with the app"
    fi
else
    fail "ttyd not running"
fi
if dexec "ps -eo user,args | grep -v grep | grep -E '^root' | grep -vE 'sleep infinity|ps -eo|grep|bash -c'"; then
    fail "root processes left besides the test harness"
else
    pass "no root processes left from startup"
fi
listen="$(dexec 'ss -Hltnp' | grep ttyd)"
echo "${listen}"
if grep -qF "${NET}.1:${INGRESS_PORT}" <<<"${listen}" && ! grep -qE "0\\.0\\.0\\.0:${INGRESS_PORT}|\\*:${INGRESS_PORT}|\\[::\\]:${INGRESS_PORT}" <<<"${listen}"; then
    pass "ttyd listens only on ${NET}.1:${INGRESS_PORT}"
else
    fail "ttyd listen address"
fi
# Only the Supervisor's ingress proxy (NET.2) may connect; another app on
# the app network (NET.5), the host itself and the LAN must not get the terminal.
if dexec "ip netns exec appnet curl -fsS --max-time 5 --interface ${NET}.2 http://${NET}.1:${INGRESS_PORT}/ | grep -qi '<html'"; then
    pass "ttyd serves the terminal page to the Supervisor (${NET}.2)"
else
    fail "ttyd page not served to the Supervisor"
fi
# curl exit 28 = timed out (the fence drops the connection).
rc="$(dexec "ip netns exec appnet curl -fsS -o /dev/null --max-time 4 --interface ${NET}.5 http://${NET}.1:${INGRESS_PORT}/ 2>/dev/null; echo \$?")"
if [ "${rc}" = 28 ]; then pass "another app (${NET}.5) cannot open the terminal (dropped)"
else fail "another app (${NET}.5) and the terminal: curl exit ${rc}, expected 28 (dropped)"; fi
if dexec "curl -fsS --max-time 4 http://${NET}.1:${INGRESS_PORT}/" >/dev/null 2>&1; then
    fail "the host itself can open the terminal"
else
    pass "the host itself cannot open the terminal"
fi
if dexec "ip netns exec landev curl -fsS --max-time 4 http://192.168.77.1:${INGRESS_PORT}/" >/dev/null 2>&1; then
    fail "ttyd reachable from the LAN"
else
    pass "ttyd not reachable from the LAN"
fi

echo "== fence-check (as claude) uses the addresses run.sh read from the bridge"
dexec 'cat /etc/fence.env'
check="$(as_claude "fence-check 192.168.77.10:80" 2>&1)"
echo "${check}"
# This test environment has no internet, so DNS and internet checks may fail.
if grep 'FAIL' <<<"${check}" | grep -vqE 'api\.anthropic\.com'; then
    fail "fence-check reported fence failures"
else
    pass "fence-check: fence, allowed and blocked checks all ok"
fi
if grep -q "ok    host loopback 127.0.0.1:9584 reachable" <<<"${check}"; then
    pass "fence-check as claude lists the allowed port 9584 as reachable"
else
    fail "fence-check as claude does not list the allowed ports"
fi
if grep -q "127.0.0.1:8888: allowed by the fence, but nothing listens there" <<<"${check}"; then
    pass "fence-check reports an allowed port with no listener as information, not a failure"
else
    fail "fence-check and an allowed port with no listener"
fi
if grep -qx "FENCE_TABLE=${TABLE}" <<<"$(dexec 'cat /etc/fence.env')" \
    && dexec "nft list table inet ${TABLE}" >/dev/null 2>&1; then
    pass "run.sh named the table ${TABLE} after the full slug"
else
    fail "table name not derived from the full slug"
fi
if grep -q "FENCE_APP_NET4=${NET}.0/23" <<<"$(dexec 'cat /etc/fence.env')"; then
    pass "run.sh read the app network ${NET}.0/23 from the bridge"
else
    fail "app network not detected"
fi

echo "== After the app stops, its terminal rule no longer acts"
dexec "pkill -x ttyd"; sleep 1
# curl exit 7 = connection refused: nothing listens, and the rule (tied to
# ttyd's socket) no longer drops the attempt.
rc="$(dexec "ip netns exec appnet curl -fsS -o /dev/null --max-time 4 --interface ${NET}.5 http://${NET}.1:${INGRESS_PORT}/ 2>/dev/null; echo \$?")"
if [ "${rc}" = 7 ]; then pass "terminal rule inert once ttyd is gone (refused, not dropped)"
else fail "after ttyd stopped: curl exit ${rc}, expected 7 (refused)"; fi

echo "== The Claude session: install on first start, and the restart prompt"
# Claude Code is not in the image; claude-session installs it on first start.
# This test network has no internet, so the install fails and the session
# must offer to retry instead of ending. A small stand-in `claude` is then put
# where the installer would put the launcher, to exercise the restart prompt:
# Enter starts it, s opens a shell, exit returns to the prompt, Ctrl-D starts
# it again. (tests/install-test.sh covers the real install, with internet.)
docker exec -i "${NAME}" sh -c 'cat > /tmp/session-test.sh && chmod 0644 /tmp/session-test.sh' <<'SCRIPT'
# Runs as claude. Waits for text in the tmux pane (up to $2 seconds).
wait_for() { for _ in $(seq "$2"); do tmux capture-pane -p -S -200 -t probe | grep -q "$1" && return 0; sleep 1; done; return 1; }
tmux -f /etc/tmux.conf new-session -d -s probe -x 120 -y 60 /usr/local/bin/claude-session
wait_for "Enter = try again" 90
mkdir -p ~/.local/bin
cat > ~/.local/bin/claude <<'STANDIN'
#!/bin/sh
[ "$1" = --version ] && { echo 0.0.0-test; exit 0; }
echo "Welcome to Claude Code, test stand-in: $*"
echo "cwd: $(pwd)"
STANDIN
chmod +x ~/.local/bin/claude
echo "TMUX-SETTINGS mouse=$(tmux show -gv mouse) status-left-length=$(tmux show -gv status-left-length)"
tmux send-keys -t probe Enter; wait_for "Enter = continue the conversation" 10
tmux send-keys -t probe s Enter; sleep 1
tmux send-keys -t probe 'echo SHELL-OK-$(id -un)' Enter; sleep 1
tmux send-keys -t probe exit Enter; sleep 1
tmux send-keys -t probe C-d; sleep 2
tmux send-keys -t probe n Enter; sleep 2
tmux capture-pane -p -S -200 -t probe
tmux kill-server
SCRIPT
pane="$(as_claude "env -i HOME=/data/home PATH=/usr/local/bin:/usr/bin:/bin TERM=xterm-256color LANG=C.UTF-8 bash /tmp/session-test.sh" 2>&1)"
# The same with a configured working directory (stand-in still installed).
docker exec -i "${NAME}" sh -c 'cat > /tmp/session-test2.sh && chmod 0644 /tmp/session-test2.sh' <<'SCRIPT'
tmux -f /etc/tmux.conf new-session -d -s probe2 -x 120 -y 40 /usr/local/bin/claude-session
for _ in $(seq 20); do tmux capture-pane -p -t probe2 | grep -q "Enter = continue the conversation" && break; sleep 1; done
tmux capture-pane -p -S -50 -t probe2
tmux kill-server
rm -f ~/.local/bin/claude
SCRIPT
pane2="$(as_claude "env -i HOME=/data/home PATH=/usr/local/bin:/usr/bin:/bin TERM=xterm-256color LANG=C.UTF-8 \
    CLAUDE_WORKDIR=projects/my-repo bash /tmp/session-test2.sh" 2>&1)"
echo "${pane}" | grep -vE '^[[:space:]]*$' | tail -25
if grep -q "Claude Code is not installed yet" <<<"${pane}" && grep -q "Installing Claude Code failed" <<<"${pane}" \
    && grep -q "Enter = try again" <<<"${pane}"; then
    pass "first start tries to install Claude Code and offers a retry when that fails"
else
    fail "install-failure path"
fi
welcomes="$(grep -c "Welcome to Claude Code, test stand-in: --remote-control Home Assistant" <<<"${pane}")"
if [ "${welcomes}" -ge 1 ]; then pass "retry starts Claude with Remote Control once it is installed"; else fail "Claude not started after install"; fi
if grep -q "Claude Code exited.  Enter = continue the conversation  ·  n = new conversation  ·  s = shell" <<<"${pane}"; then
    pass "restart prompt shown after Claude exits (continue / new / shell)"
else
    fail "no restart prompt"
fi
plain="$(grep -c "stand-in: --remote-control Home Assistant$" <<<"${pane}")"
continued="$(grep -c "stand-in: --remote-control Home Assistant --continue$" <<<"${pane}")"
echo "starts with --continue: ${continued}; without (after n): ${plain}"
# Starts: after installing (continue), Ctrl-D (continue), n (new).
if [ "${continued}" -ge 2 ] && [ "${plain}" -ge 1 ]; then
    pass "starts with --continue (also on first start), and fresh after n"
else
    fail "continue/new behaviour"
fi
if grep -q "SHELL-OK-claude" <<<"${pane}"; then pass "s opens a shell as claude"; else fail "shell from the prompt"; fi
if [ "${welcomes}" -ge 2 ]; then pass "exit returns to the prompt and Ctrl-D starts Claude again"; else fail "Claude not restarted (starts: ${welcomes})"; fi
if [ "$(stat -c %u "${DATA_DIR}/home")" = 10000 ]; then pass "/data/home owned by uid 10000"; else fail "/data/home owner"; fi
if grep -qx "cwd: /data/home/workspace" <<<"${pane}"; then pass "Claude starts in ~/workspace by default"; else fail "default working directory"; fi
if grep -q "TMUX-SETTINGS mouse=off status-left-length=20" <<<"${pane}"; then
    pass "tmux mouse mode off (browser selection copies), status label not cut off"
else
    fail "tmux settings: $(grep TMUX-SETTINGS <<<"${pane}")"
fi
echo "${pane2}" | grep -E "stand-in|cwd:"
if grep -q "stand-in: --remote-control Home Assistant: my-repo" <<<"${pane2}" \
    && grep -qx "cwd: /data/home/projects/my-repo" <<<"${pane2}"; then
    pass "working_directory projects/my-repo: Claude starts there, session named after it"
else
    fail "configured working directory"
fi

echo "== An invalid working_directory stops the app with a clear message"
bad_data="${DATA_PARENT}/invalid_ha_fenced_claude_code"
mkdir -p "${bad_data}"
echo '{"allowed_localhost_ports": [], "working_directory": "../../etc"}' > "${bad_data}/options.json"
out="$(docker run --rm -v "${bad_data}:/data" "${IMAGE}" 2>&1)"
echo "${out}" | tail -1
if grep -q "invalid working_directory '../../etc'" <<<"${out}"; then pass "invalid working_directory refused"; else fail "invalid working_directory accepted"; fi

echo
if [ "${fails}" -eq 0 ]; then echo "ALL TESTS PASSED"; else echo "${fails} TEST(S) FAILED"; fi
exit "${fails}"
