#!/bin/bash
# Test of the Claude Code install and self-update path, with internet access:
#   - first start: claude-session installs the latest Claude Code into the
#     home of the app's user (uid 10000, no capabilities) and starts it;
#   - the files land where config.yaml's backup_exclude leaves them out of
#     HA backups;
#   - self-update: an older version updates itself (`claude update`, the same
#     mechanism as the background auto-updater), as the app's user;
#   - restore: with what backups leave out removed, the next start installs
#     Claude Code again.
# Needs: docker, the image (tests/build-local.sh), internet access.
#
# Usage: tests/install-test.sh [-h | --help]   (exit status: number of failures)
#
# Settings (environment variables):
#   IMAGE        image to test (default: ha-fenced-claude-code:local)
#   OLD_VERSION  Claude Code version installed for the self-update check
#                (default: 2.1.325)
#   TEST_CA      behind a TLS-inspecting proxy: a CA file (PEM) for curl and
#                Claude inside the test container
#   https_proxy / HTTPS_PROXY
#                proxy for the test container (which then uses the host's
#                network)
set -uo pipefail

# -h / --help: print the comment block at the top of this file.
if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    sed -n '2,/^set /{/^set /d; s/^# \{0,1\}//; p}' "$0"
    exit 0
fi
cd "$(dirname "$0")/.." || exit 1

IMAGE="${IMAGE:-ha-fenced-claude-code:local}"
NAME="install-test-$$"
OLD_VERSION="${OLD_VERSION:-2.1.325}"
fails=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; fails=$((fails + 1)); }

run_args=(--rm -d --name "${NAME}" --entrypoint sleep)
user_env=(HOME=/data/home USER=claude SHELL=/bin/bash LANG=C.UTF-8 TERM=xterm-256color
    PATH=/data/home/.local/bin:/usr/local/bin:/usr/bin:/bin)
proxy="${https_proxy:-${HTTPS_PROXY:-}}"
if [ -n "${proxy}" ]; then
    run_args+=(--network host)
    user_env+=("https_proxy=${proxy}" "HTTPS_PROXY=${proxy}")
fi
if [ -n "${TEST_CA:-}" ]; then
    run_args+=(-v "${TEST_CA}:/test-ca.pem:ro")
    user_env+=(CURL_CA_BUNDLE=/test-ca.pem NODE_EXTRA_CA_CERTS=/test-ca.pem SSL_CERT_FILE=/test-ca.pem)
fi
docker run "${run_args[@]}" "${IMAGE}" infinity >/dev/null || exit 1
trap 'docker stop -t 1 "${NAME}" >/dev/null 2>&1' EXIT
docker exec "${NAME}" sh -c 'mkdir -p /data/home && chown claude:claude /data/home'

# as_claude SCRIPT: run SCRIPT like the app does (uid 10000, no caps, no_new_privs).
as_claude() {
    docker exec -i "${NAME}" setpriv --reuid=claude --regid=claude --init-groups \
        --inh-caps=-all --ambient-caps=-all --bounding-set=-all --no-new-privs \
        -- env -i "${user_env[@]}" bash -c "$1"
}

# start_session: run claude-session in tmux until Claude itself is running.
# shellcheck disable=SC2016  # the script runs inside the container
start_session() {
    as_claude 'tmux -f /etc/tmux.conf new-session -d -s main -x 120 -y 40 /usr/local/bin/claude-session
        for _ in $(seq 240); do
            pgrep -u claude -f "^(/[^ ]*/)?claude --remote-control" >/dev/null && break
            tmux capture-pane -p -t main | grep -q "Enter = try again" && break
            sleep 1
        done
        sleep 3
        tmux capture-pane -p -S -100 -t main | grep -vE "^[[:space:]]*$" | grep -vE "[░▓█]" | head -15'
}
stop_session() { as_claude 'tmux kill-server 2>/dev/null; pkill -u claude claude 2>/dev/null; true'; }

echo "== First start installs Claude Code"
start_session
version="$(as_claude 'claude --version 2>/dev/null')"
if [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then pass "installed: ${version}"; else fail "not installed (${version})"; fi
if as_claude 'pgrep -u claude -f "^(/[^ ]*/)?claude --remote-control Home Assistant"' >/dev/null; then
    pass "claude-session started it with Remote Control"
else
    fail "Claude not running after the install"
fi
pid="$(as_claude 'pgrep -u claude -f "^(/[^ ]*/)?claude --remote-control Home Assistant" | head -n1')"
if [ -n "${pid}" ] && ! as_claude "grep -qz '^DISABLE_AUTOUPDATER=' /proc/${pid}/environ"; then
    pass "auto-updater not disabled in Claude's environment"
else
    fail "DISABLE_AUTOUPDATER set (or Claude not running)"
fi
if docker exec "${NAME}" test -e /etc/claude-code/managed-settings.json; then
    fail "the image ships managed settings (they would override Claude's own settings)"
else
    pass "no managed settings: Claude's own settings (auto-updater, permission mode) apply"
fi
owner="$(docker exec "${NAME}" stat -c %U /data/home/.local/share/claude/versions)"
if [ "${owner}" = claude ]; then pass "versions owned by claude (it can update itself)"; else fail "versions owned by ${owner}"; fi

echo "== The installed files are what backups leave out"
excludes="$(sed -n '/^backup_exclude:/,/^[a-z]/p' ha_fenced_claude_code/config.yaml | sed -nE 's/^  - (.*)$/\1/p')"
big="$(docker exec "${NAME}" sh -c 'cd /data && du -sm home/.local/share/claude | cut -f1')"
for path in home/.local/share/claude home/.local/state/claude home/.claude/downloads; do
    if grep -qx "${path}" <<<"${excludes}"; then pass "backup_exclude has ${path}"; else fail "backup_exclude lacks ${path}"; fi
done
kept="$(docker exec "${NAME}" sh -c 'cd /data && du -sm --exclude=home/.local/share/claude --exclude=home/.local/state/claude --exclude=home/.claude/downloads home | tail -1 | cut -f1')"
echo "Claude Code itself: ${big} MB (left out of backups); rest of /data/home: ${kept} MB"
if [ "${kept}" -lt 20 ]; then pass "backed-up part of /data/home stays small (${kept} MB)"; else fail "backed-up part is ${kept} MB"; fi

echo "== Self-update as the app's user (older version -> latest)"
stop_session
as_claude "curl -fsSL https://claude.ai/install.sh -o /tmp/install.sh && bash /tmp/install.sh ${OLD_VERSION} >/dev/null 2>&1; claude --version"
before="$(as_claude 'claude --version 2>/dev/null')"
as_claude 'claude update 2>&1 | tail -3'
after="$(as_claude 'claude --version 2>/dev/null')"
echo "before: ${before}; after: ${after}"
if [[ "${before}" == "${OLD_VERSION}"* ]] && [ "${after}" != "${before}" ] && [[ "${after}" =~ ^[0-9] ]]; then
    pass "Claude Code updated itself (${before%% *} -> ${after%% *})"
else
    fail "self-update (before ${before}, after ${after})"
fi

echo "== After a restore (what backups leave out is gone), the next start installs it again"
as_claude 'rm -rf ~/.local/share/claude ~/.local/state/claude ~/.claude/downloads'
if as_claude 'claude --version' >/dev/null 2>&1; then fail "claude still works without its versions"; else pass "launcher left dangling, as after a restore"; fi
start_session
version="$(as_claude 'claude --version 2>/dev/null')"
if [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then pass "reinstalled on start: ${version}"; else fail "not reinstalled (${version})"; fi
stop_session

echo
if [ "${fails}" -eq 0 ]; then echo "ALL TESTS PASSED"; else echo "${fails} TEST(S) FAILED"; fi
exit "${fails}"
