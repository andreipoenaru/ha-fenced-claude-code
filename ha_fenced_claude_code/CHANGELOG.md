# Changelog

## 0.1.0

First release.

- Claude Code in a sidebar terminal (ttyd + tmux), for Home Assistant admins
  only (enforced from Home Assistant Core 2026.11.0), and remotely through
  Remote Control from the Claude app and claude.ai/code.
- Claude starts with the app and continues its last conversation, in a
  working directory you choose (`working_directory`).
- A firewall scoped to the app's container blocks Home Assistant, the
  Supervisor, the other apps, every address of the host, ports the host
  forwards to other apps, and broadcast and multicast, and caps the app's
  connections; the LAN, the internet and the host-loopback ports you allow
  (`allowed_localhost_ports`, for example ha-mcp's) stay reachable.
- The terminal accepts connections only from Home Assistant's ingress proxy.
- No Supervisor, Home Assistant, auth or Docker API access, and no shared
  folders. Claude runs as an unprivileged user with no capabilities and
  `no_new_privs`, under the app's own AppArmor profile.
- Claude Code is installed on the first start with Anthropic's installer and
  keeps itself up to date; it is left out of backups, while Claude's login,
  settings, history and home folder are kept.
- `fence-check` shows what the fence blocks and allows.
