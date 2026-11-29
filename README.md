# HA Fenced Claude Code

A Home Assistant app that runs [Claude Code](https://code.claude.com) on
your Home Assistant machine without the special access apps normally get. A
firewall scoped to its own container fences it off from Home Assistant, the
Supervisor, the other apps and the host itself; it keeps the LAN and the
internet, and reaches Home Assistant only through loopback ports you allow,
such as [ha-mcp](https://github.com/homeassistant-ai/ha-mcp). You use Claude
from the app's sidebar terminal or remotely, through Remote Control, without
exposing anything on your network to the internet.

- Sidebar terminal (ttyd + tmux), admins only (enforced from HA Core
  2026.11.0), plus Remote Control from the Claude app and claude.ai/code.
- Claude starts with the app and continues its last conversation, in a
  working directory you choose (for example a cloned Git repository).
- An nftables fence matched by the container's cgroup, so it also fences
  root processes inside the container: it blocks every address of the host,
  ports the host forwards to other apps, the Supervisor's app network and
  broadcast/multicast, and caps the app's connections; the terminal port
  accepts only the Supervisor's ingress proxy.
- No Supervisor, Core, auth or Docker API access, and no shared folders.
- Claude runs unprivileged, with no capabilities and `no_new_privs`.
- A custom AppArmor profile: Docker's default protections, plus a rule
  against the host's abstract Unix sockets (which the firewall cannot filter)
  that takes effect once Home Assistant OS ships an AppArmor supporting it.
- Claude Code is installed on first start and keeps itself up to date; it is
  left out of HA backups, while Claude's login, settings, history and the
  files in its home folder are kept.

**See [the app's documentation](ha_fenced_claude_code/DOCS.md)** for why and
how it is fenced, the full list of what is and isn't reachable, setup, usage,
options and known limits. It is the same text Home Assistant shows on the
app's Documentation tab.

## Installation

[![Add repository](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fandreipoenaru%2Fha-fenced-claude-code)

Or add `https://github.com/andreipoenaru/ha-fenced-claude-code` under
**Settings → Apps → App store → ⋮ → Repositories**.

Supported architectures: `amd64`, `aarch64`.

## Development

```sh
tests/build-local.sh   # build the image for this machine
tests/fence-test.sh    # end-to-end test of the fence and startup (root, docker)
tests/install-test.sh  # Claude Code install, self-update and restore (internet)
```

Each test script explains its settings (environment variables) with `--help`.

Images are built by GitHub Actions and published to GHCR as
`ghcr.io/andreipoenaru/{arch}-ha-fenced-claude-code` when a `v*` tag matching
the version in `config.yaml` is pushed.

## Credits and license

Inspired by [Claude Terminal Pro](https://github.com/ESJavadex/claude-code-ha).
MIT licensed; see [LICENSE](LICENSE).

"Claude" is a trademark of Anthropic. This project is not affiliated with or
endorsed by Anthropic.
