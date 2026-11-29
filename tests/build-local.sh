#!/bin/bash
# Build the app image for this machine's architecture with the same command
# the Supervisor runs for a local app (as seen in its log), including the
# BUILD_FROM it always passes (HA's Alpine base image by default), so a
# Dockerfile that wrongly relies on BUILD_FROM fails here too.
#
# Usage: tests/build-local.sh [-h | --help]
#
# Settings (environment variables):
#   IMAGE                  tag of the built image
#                          (default: ha-fenced-claude-code:local)
#   BASE_IMAGE             the Debian image to build on, e.g. a Docker Hub
#                          mirror (default: docker.io/library/debian:trixie-slim)
#   BUILD_CA               behind a TLS-inspecting proxy: a CA file (PEM); a
#                          throwaway local base image then trusts it for apt
#                          and curl, and the app is built on top of it
#   http_proxy, https_proxy, HTTP_PROXY, HTTPS_PROXY, no_proxy, NO_PROXY
#                          passed to the build (which then uses the host's
#                          network)
#   SUPERVISOR_BUILD_FROM  the BUILD_FROM passed, as the Supervisor does
#                          (default: ghcr.io/home-assistant/base:latest)
set -euo pipefail

# -h / --help: print the comment block at the top of this file.
if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    sed -n '2,/^set /{/^set /d; s/^# \{0,1\}//; p}' "$0"
    exit 0
fi
cd "$(dirname "$0")/../ha_fenced_claude_code"

version="$(sed -nE 's/^version: *"?([^"]+)"?$/\1/p' config.yaml)"
case "$(uname -m)" in
    x86_64) arch=amd64 platform=linux/amd64 ;;
    aarch64) arch=aarch64 platform=linux/arm64 ;;
    *) echo "unsupported machine $(uname -m)" >&2; exit 1 ;;
esac

proxy_args=()
for v in http_proxy https_proxy HTTP_PROXY HTTPS_PROXY no_proxy NO_PROXY; do
    if [ -n "${!v:-}" ]; then
        proxy_args+=(--build-arg "${v}=${!v}")
    fi
done
if [ -n "${http_proxy:-}${https_proxy:-}${HTTP_PROXY:-}${HTTPS_PROXY:-}" ]; then
    proxy_args+=(--network host)
fi

base_args=()
pull=(--pull)
if [ -n "${BASE_IMAGE:-}" ]; then
    base_args=(--build-arg "BASE_IMAGE=${BASE_IMAGE}")
fi
if [ -n "${BUILD_CA:-}" ]; then
    ctx="$(mktemp -d)"
    trap 'rm -r -- "${ctx:?}"' EXIT
    cp "${BUILD_CA}" "${ctx}/build-ca.pem"
    cat > "${ctx}/Dockerfile" <<DOCKERFILE
FROM ${BASE_IMAGE:-docker.io/library/debian:trixie-slim}
COPY build-ca.pem /etc/ssl/build-ca.pem
RUN chmod 0644 /etc/ssl/build-ca.pem \\
    && echo 'Acquire::https::CAInfo "/etc/ssl/build-ca.pem";' > /etc/apt/apt.conf.d/99build-ca \\
    && sed -i 's|http://deb.debian.org|https://deb.debian.org|g' /etc/apt/sources.list.d/debian.sources
ENV CURL_CA_BUNDLE=/etc/ssl/build-ca.pem
DOCKERFILE
    docker build "${proxy_args[@]}" --tag ha-fenced-claude-code-base:local "${ctx}"
    base_args=(--build-arg "BASE_IMAGE=ha-fenced-claude-code-base:local")
    pull=()   # the base image exists only locally
fi

# Mirrors the Supervisor's command; only the tag, proxy and base overrides differ.
docker buildx build . --tag "${IMAGE:-ha-fenced-claude-code:local}" --file Dockerfile \
    --platform "${platform}" "${pull[@]}" \
    --label "io.hass.version=${version}" --label "io.hass.arch=${arch}" \
    --label io.hass.type=app --label "io.hass.name=HA Fenced Claude Code" \
    --build-arg "BUILD_VERSION=${version}" --build-arg "BUILD_ARCH=${arch}" \
    --build-arg "BUILD_FROM=${SUPERVISOR_BUILD_FROM:-ghcr.io/home-assistant/base:latest}" \
    "${base_args[@]}" "${proxy_args[@]}" --load
