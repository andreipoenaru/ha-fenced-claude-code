# The base image is chosen here, not by the Supervisor: it always passes
# BUILD_FROM (by default HA's Alpine base image), so this file deliberately
# uses its own argument, which only local test builds override.
ARG BASE_IMAGE=docker.io/library/debian:trixie-slim
# The tag is in BASE_IMAGE, which hadolint cannot see through.
# hadolint ignore=DL3006
FROM ${BASE_IMAGE}

LABEL org.opencontainers.image.title="HA Fenced Claude Code" \
      org.opencontainers.image.source="https://github.com/andreipoenaru/ha-fenced-claude-code" \
      org.opencontainers.image.licenses="MIT"

ARG TTYD_VERSION=1.7.7
ARG TTYD_SHA256_AMD64=8a217c968aba172e0dbf3f34447218dc015bc4d5e59bf51db2f2cd12b7be4f55
ARG TTYD_SHA256_ARM64=b38acadd89d1d396a0f5649aa52c539edbad07f4bc7348b27b4f4b7219dd4165
ARG CLAUDE_UID=10000

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bash-completion ca-certificates curl git iproute2 jq less nano \
        nftables openssh-client procps ripgrep tmux util-linux zstd \
    && rm -rf /var/lib/apt/lists/*

# ttyd (upstream static build), pinned by version and SHA-256. Claude Code is
# not part of the image: claude-session installs it into Claude's home on
# first start with Anthropic's installer, and it then updates itself.
RUN case "$(dpkg --print-architecture)" in \
        amd64) ttyd_arch=x86_64;  ttyd_sha="${TTYD_SHA256_AMD64}" ;; \
        arm64) ttyd_arch=aarch64; ttyd_sha="${TTYD_SHA256_ARM64}" ;; \
        *) echo "unsupported architecture" >&2; exit 1 ;; \
    esac \
    && curl -fsSL -o /tmp/ttyd \
        "https://github.com/tsl0922/ttyd/releases/download/${TTYD_VERSION}/ttyd.${ttyd_arch}" \
    && echo "${ttyd_sha}  /tmp/ttyd" | sha256sum -c - \
    && install -m 0755 /tmp/ttyd /usr/local/bin/ttyd \
    && rm -f /tmp/ttyd \
    && /usr/local/bin/ttyd --version

# Claude's user: fixed uid, home in /data/home (created at start).
# No sudo in the image; strip setuid/setgid bits as defence in depth
# (no_new_privs already stops them from raising privileges).
RUN groupadd --gid "${CLAUDE_UID}" claude \
    && useradd --uid "${CLAUDE_UID}" --gid claude --home-dir /data/home \
        --no-create-home --shell /bin/bash claude \
    && { find / -xdev -perm /6000 -type f -exec chmod a-s {} + || true; }

COPY rootfs/ /
RUN chmod 0755 /usr/local/bin/run.sh /usr/local/bin/fence-firewall.sh \
        /usr/local/bin/claude-session /usr/local/bin/fence-check \
        /usr/local/bin/start-terminal

ENV LANG=C.UTF-8

WORKDIR /
ENTRYPOINT ["/usr/local/bin/run.sh"]
