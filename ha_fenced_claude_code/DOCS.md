# HA Fenced Claude Code

**HA Fenced Claude Code** runs [Claude Code](https://code.claude.com) on your
Home Assistant machine without the special access a Home Assistant app would
normally get.

Apps can be granted access to the Supervisor and Home Assistant APIs, to Home
Assistant's configuration and other apps' files, and to every other app over
the Supervisor's app network (a private network inside the Home Assistant
machine, separate from your LAN). This app asks for none of that, and fences
itself in at start: a firewall scoped to its own container blocks Home
Assistant, the Supervisor, the other apps and every address of the host
itself. What remains is what any computer on your network has: the LAN and
the internet (without broadcast or multicast), plus the doors you open on
purpose: ports on the host's loopback that you allow, such as
[ha-mcp](https://github.com/homeassistant-ai/ha-mcp), whose own allowlist
decides what Claude may do in Home Assistant. (On current Home Assistant OS,
the host's abstract Unix sockets also stay reachable; see
[Known limits](#known-limits) at the end.)

You use Claude from the app's sidebar terminal, or remotely from the Claude
app and claude.ai/code through Remote Control. Remote Control connects
outward from the app, so remote sessions reach your home network's resources,
such as an MCP server listening only on your Home Assistant machine, without
exposing anything on your network to the internet: no open ports, no port
forwarding, no tunnel.

## Before installing

1. Update Home Assistant Core to **2026.11.0 or later**. Before that version
   `panel_admin` does not stop non-admin users from opening the terminal.
2. In ha-mcp, set Network access to **This machine only**, and note its port
   (9584 by default) and its secret path: you need both below.
3. Make sure the Home Assistant machine has internet access and about 1 GB of
   free disk space and 512 MB of free memory: Claude Code is downloaded on
   the first start.

## On first start

1. **Allow ha-mcp's port.** In the app's **Configuration** tab, add ha-mcp's
   port to **Allowed host-loopback ports** and save. With more than one port,
   use **⋮ → Edit in YAML**: the form may show the list as an empty box (see
   [Options](#options), below).
2. **Start the app** in its **Info** tab. To have the terminal in the
   sidebar, turn on **Show in sidebar** there.
3. **Open the terminal:** **Claude Code** in the sidebar, or **Open Web UI**
   in the Info tab. On the very first start the terminal installs Claude
   Code: Anthropic's official installer downloads the latest version (about
   400 MB on disk) and checks it against the release's checksums; this takes
   a minute or so. If it fails, for example without internet access, the
   terminal says so; press Enter to try again.
4. **Log in** when Claude asks: choose your Claude account (subscription),
   open the link it shows, and paste the code you get back into the
   terminal.
5. **Trust the folder** when Claude asks whether to trust
   `/data/home/workspace`, the folder it works in.
6. **Register ha-mcp.** Type `/exit` to leave Claude. The terminal shows
   *Claude Code exited. Enter = continue the conversation · n = new
   conversation · s = shell*; type `s` and Enter for a shell, then run (with
   your port and secret path):

   ```sh
   claude mcp add --transport http --scope user ha-mcp http://127.0.0.1:9584/<secret path>
   ```

   Type `exit` to return to that line, and press Enter to start Claude
   again.
7. **Try it:** ask Claude something that uses Home Assistant, for example
   "list my lights". The session also appears as **"Home Assistant"** in the
   Claude app and on claude.ai/code (Remote Control), where you can continue
   it from anywhere.

From now on Claude starts with the app and continues its last conversation;
you only open the terminal when you want to.

Optional:

- **Choose Claude's permission mode,** for example auto mode, where a model
  reviews each action and asks you only when needed; and/or have Claude ask
  before every Home Assistant action. See [Permissions](#permissions), under
  Using Claude.
- **Choose the update channel:** Claude Code updates itself and follows the
  `latest` release channel by default. To stay about a week behind and skip
  releases with major regressions, choose `stable` in Claude's `/config`. See
  [Updates and backups](#updates-and-backups), under Using Claude.
- **Work on a Git repository** instead of `~/workspace`: see
  [Working on a Git repository](#working-on-a-git-repository), under Using Claude.
- **Check the fence** with `fence-check` in a shell: see
  [Checking the fence](#checking-the-fence), below.
- **Copying text:** inside Claude, hold **Option** (Mac) or **Shift**
  (Windows, Linux) while selecting with the mouse; in a shell, just select.
  See [Copying and scrolling](#copying-and-scrolling), under Using Claude.

## Using Claude

Claude starts with the app: a persistent tmux session runs
`claude --remote-control "Home Assistant"` in `/data/home/workspace` (see the
`working_directory` option). Thanks to Remote Control, that session also
appears as "Home Assistant" in the Claude app and on claude.ai/code, and you
can use it from there: you don't need to open the app's terminal for Claude
to run. When you open **Claude Code** in the sidebar, the terminal attaches
to that same session.

The first login and the question whether to trust the folder are answered in
the terminal; until then, the session does not appear in the Claude app.
When the app starts again (after a restart, an update or a reboot), Claude
continues the most recent conversation in that folder (`--continue`), if
there is one.

For the steps on the very first start (installing Claude Code, logging in,
registering ha-mcp), see [On first start](#on-first-start) above.

### Updates and backups

Claude Code is not part of the app's image: it lives in Claude's home folder
and keeps itself up to date with its own background updater, like any native
install (the release channel, `latest` or `stable`, is set in Claude's
`/config`). A new version takes effect the next time Claude starts. Updates of
the app itself bring the terminal, the firewall and the scripts, not Claude
Code.

The login, settings, permission rules, MCP configuration and session history
live in `/data/home`, which Home Assistant backups include. Claude Code itself
(`/data/home/.local/share/claude`, about 400 MB per version) is left out of
backups to keep them small; after restoring a backup, the first start
downloads it again.

### Permissions

The app does not change Claude Code's permission settings: Claude starts in
its own default permission mode, and Shift+Tab switches modes during a
session. Approvals are managed as in any Claude Code install: "don't ask
again" on a prompt, `/permissions` for the rules. To choose the mode Claude
starts in, set it in Claude's settings (`~/.claude/settings.json`, kept in
`/data/home`), for example auto mode, where a model reviews each action and
asks you only when needed:

```json
{ "permissions": { "defaultMode": "auto" } }
```

To have Claude ask before **every** Home Assistant action, whatever the
mode, add an *ask* rule for ha-mcp's tools (with the server name you
registered); ask rules prompt in every mode, including auto and bypass:

```json
{ "permissions": { "ask": ["mcp__ha-mcp__*"] } }
```

Narrow it to individual tools (`mcp__ha-mcp__<tool>`) to confirm only the
ones that change things. ha-mcp's own allowlist still decides what Claude
can do in Home Assistant at all.

### Copying and scrolling

- **In a shell**, select text with the mouse to copy it to the clipboard, as
  in other browser terminals.
- **Inside Claude Code**, hold **Option** (Mac) or **Shift** (Windows, Linux)
  while selecting with the mouse: Claude takes the mouse for scrolling, so a
  plain drag selects nothing.
- **Scrolling:** inside Claude Code, the mouse wheel scrolls the
  conversation; elsewhere, press `Ctrl-b [` to scroll back, then the arrow
  keys or PgUp/PgDn, and `q` to leave.

(Behind the scenes: tmux's mouse mode is off so that selections reach the
browser terminal, which copies them; Claude's own mouse clicks and
selection are turned off (`CLAUDE_CODE_DISABLE_MOUSE_CLICKS=1`), so it keeps
only the wheel; and the browser terminal is set up so that Option/Shift
always selects. It cannot receive the clipboard requests
programs such as tmux or Claude send themselves.)

### Leaving and restarting Claude

- Leave Claude with `/exit`, or with Ctrl-C or Ctrl-D (press it twice if
  Claude asks).
- When Claude exits, the terminal shows:

  ```
  Claude Code exited.  Enter = continue the conversation  ·  n = new conversation  ·  s = shell (exit returns here):
  ```

  Enter (or Ctrl-D) starts Claude again with Remote Control and continues
  the conversation; `n` starts a new one; `s` opens a shell as `claude`, and
  `exit` in that shell returns to this line. The session never ends this way.
  To go back to an older conversation, use `/resume` inside Claude.
- `Ctrl-b c` opens another tmux window with a shell at any time, even while
  Claude runs (`Ctrl-b n` / `Ctrl-b p` switch windows).
- If Claude Code went missing (for example after a restore), Enter on that
  line installs it again.
- To start Claude by hand from a shell, in the folder to work in:
  - `claude --remote-control "<name>"`: a new session with Remote Control,
    shown under that name in the Claude app;
  - add `--continue` to resume the last conversation, or `--resume` to pick
    one.

If the terminal ever shows as disconnected, reload the page: it reattaches to
the same tmux session, or starts a new one if it ended.

### Working on a Git repository

1. From a shell, clone the repository into Claude's home, for example
   `mkdir -p ~/projects && cd ~/projects && git clone <url>`. GitHub and other
   hosts on the internet are reachable; `git` and `ssh` are installed. An SSH
   key (`ssh-keygen`, in `~/.ssh`) or a token in git's credential store lives
   in `/data/home`, so it is included in Home Assistant's backups, like the
   Claude login.
2. Set the `working_directory` option to the repository's folder, relative
   to `/data/home` (for example `projects/my-repo`), and restart the app.
   Claude starts there, and the Remote Control session is named
   "Home Assistant: my-repo". Or, for a one-off, start Claude by hand in that
   folder from a shell (see above); several tmux windows (`Ctrl-b c`) can run
   Claude in different folders, each with its own Remote Control session.
3. Claude asks whether to trust the folder. Trust only repositories you know:
   a trusted repository's `.claude/settings.json` (including hooks),
   `.mcp.json` and `CLAUDE.md` take effect.

Repositories in `/data/home` persist and are included in backups, `.git`
included. There is no root access and no `sudo`, so build tools are
installed per user, into the home folder (for example `uv` or
`pip install --user` for Python, `nvm` for Node, `rustup` for Rust); they
persist and are backed up too.

## What Claude can and cannot reach

| Target | Address (standard Supervisor network) | Reachable |
| --- | --- | --- |
| ha-mcp (and any other port you allow) | `127.0.0.1:<port>`, `[::1]:<port>` | ✅ yes |
| Supervisor DNS | `172.30.32.3:53` | ✅ yes |
| Other devices on your LAN (unicast) | your local subnets | ✅ yes |
| Internet | any public address | ✅ yes |
| The host itself: HA Core and any other service on any of its addresses | `127.0.0.0/8`, `::1`, the host's LAN IP, `172.17.0.1`, `172.30.32.1`, its IPv6 addresses | ❌ no |
| Ports other apps publish on the host's LAN IP | `<host LAN IP>:<port>` | ❌ no |
| The Supervisor and other apps on the app network | `172.30.32.0/23`, `fd0c:ac1e:2100::/48`, IPv6 link-local on `hassio` | ❌ no |
| Broadcast and multicast (a copy reaches host services, e.g. HA's mDNS/SSDP discovery) | `255.255.255.255`, directed broadcasts, `224.0.0.0/4`, `ff00::/8` | ❌ no |
| Abstract Unix sockets of host processes (e.g. `@/run/rpcbind.sock`) | — | ⚠️ **yes on current Home Assistant OS**; blocked by the app's AppArmor profile once HAOS's AppArmor supports it (see below) |
| HA files and other apps' folders | — | ❌ no (nothing is mapped) |

The app network, ingress, Supervisor and DNS addresses are read at every
start from the kernel's route for the `hassio` bridge (the host's side of the
app network). If that route is missing or doesn't have the Supervisor's
layout, the app does not start.

### How the firewall works

The firewall is an nftables table in the host's firewall, named after the
app's full slug (for example `inet fence_local_ha_fenced_claude_code` for a
local copy). It applies only to connections opened from this app's container,
whichever process opens them (root included), and leaves all other traffic on
the host alone. For those connections, in order:

1. replies on connections that are already allowed pass (the terminal,
   Remote Control, web traffic);
2. new connections beyond the app's caps are refused: at most 1024 open and
   100 new per second, because the host's connection-tracking table is shared
   with Home Assistant and every host-network app, and a full table stops all
   of them from opening connections;
3. DNS to the Supervisor's DNS server and the allowed ports on the host's
   loopback pass;
4. broadcast and multicast are blocked: the kernel also delivers a copy to
   host services listening on all addresses, such as Home Assistant's mDNS
   and SSDP discovery;
5. any address of the host itself is blocked (checked per packet, so it
   follows DHCP changes and new interfaces);
6. connections the host's NAT redirects (ports other apps publish) are
   blocked;
7. anything leaving through the `hassio` bridge (the Supervisor and other
   apps, also over IPv6 link-local) is blocked, with the loopback and
   app-network address ranges as a backstop;
8. everything else (unicast to LAN devices and the internet) passes.

Blocked TCP connections are reset at once ("connection refused"); other
blocked traffic is dropped ("operation not permitted"). Each rule carries a
comment saying what it does and why, shown by
`nft list table inet fence_<full slug>`. If the table cannot be loaded and
verified, the app does not start.

The same table guards the terminal: ttyd has no login of its own, so it
accepts connections only from the Supervisor's ingress proxy. Other apps on
the app network, which can reach the address ttyd listens on, are dropped.
This rule is tied to ttyd's own listening socket, so it stops acting when
the app stops.

### AppArmor

The app ships its own AppArmor profile (`apparmor.txt`), which the
Supervisor loads in place of its default one. It keeps the protections of
Docker's default container profile and adds one rule: no connecting or
sending to abstract Unix sockets. These are named sockets that belong to a
network namespace rather than to the filesystem; because the app shares the
host's network namespace, it could otherwise reach every abstract socket a
host process listens on, and the firewall cannot filter Unix sockets. 

That rule needs both a kernel that mediates Unix sockets in AppArmor
(mainline Linux 6.17 or later, as in current Home Assistant OS) and AppArmor
userspace tools that support it. Home Assistant OS currently ships AppArmor
3.1, which does not, so on today's HAOS the rule is left out and abstract
sockets stay reachable (see Known limits). The profile pins no policy format,
so the rule takes effect without any change once HAOS ships a newer
AppArmor. `fence-check` shows the active profile, tries each listening
abstract socket, and warns if one is reachable while the profile is active.
The profile's other protections (those of Docker's default profile) apply
either way.

Claude runs as the user `claude` (uid 10000) with no capabilities and
`no_new_privs`; there is no `sudo`, and the image has no setuid programs, so
Claude cannot become root or change the firewall. The container itself keeps
`NET_ADMIN`: a root process started later with `docker exec` (which needs root
on the host) is fenced but could delete the app's firewall table.

## Checking the fence

Run `fence-check` in a shell in the app (optionally with a device on your
LAN: `fence-check <LAN IP>:<port>`). It lists what the fence drops (the
host's loopback, every address of the host, broadcast and multicast, the
Supervisor, another app), what stays reachable (the allowed ports, the
internet, the LAN device), the privileges of the current user, and the
abstract Unix sockets the fence cannot cover (see Known limits).
`fence-check --help` explains each section and result.

To check it as container root as well, run the same command from the host
(for example with the Advanced SSH & Web Terminal app, protection mode off):

```sh
docker exec "$(docker ps --format '{{.Names}}' | grep ha_fenced_claude_code)" fence-check
```

To see the loaded rules with their comments:

```sh
docker exec "$(docker ps --format '{{.Names}}' | grep ha_fenced_claude_code)" nft list table inet fence_local_ha_fenced_claude_code
```

(the app's log names its table).

## Options

- `allowed_localhost_ports`: TCP ports on the host's loopback (`127.0.0.1`
  and `::1`) that Claude may reach, for example ha-mcp's port. Empty by
  default.
- `working_directory`: the folder Claude starts in, relative to Claude's home
  folder (`/data/home`); created if missing. Default `workspace`. Other than
  the default, its last part is added to the Remote Control session's name
  (for example `projects/my-repo` gives "Home Assistant: my-repo").

With more than one port, the Configuration tab may show this option as an
empty box: Home Assistant's form does not display lists of ports. The values
are still stored and validated. Use **⋮ → Edit in YAML** to see and edit
them:

```yaml
allowed_localhost_ports:
  - 9584
  - 8888
```

## Known limits

- The container shares the host's kernel; keep Home Assistant OS updated.
- Only one copy of this app (for example a local copy and the repository
  version) can run at a time, since both use the same terminal port. Each has
  its own firewall table, so starting one never removes the other's fence.
- The app's root holds `NET_ADMIN` at every start until the privileges are
  dropped, so Home Assistant rates the app's security lower.
- Devices on your LAN without a login stay reachable.
- **The app can see the host's network connections.** Because it shares the
  host's network namespace, `/proc/net/tcp` (and `ss`) list the host's
  listening ports and open connections, with local and remote addresses,
  including those of Home Assistant and host-network apps; never their
  contents. Hiding them would need the app's own network namespace, which
  would cut it off from ha-mcp on the host's loopback.
- **Abstract Unix sockets of host processes are reachable on current Home
  Assistant OS.** The firewall cannot filter Unix sockets, and the app's
  AppArmor rule against them is not enforced by HAOS's current AppArmor
  (3.1); Landlock, the other kernel mechanism that could block them, is not
  enabled in the HAOS kernel. `fence-check` lists the sockets present: on a
  typical system that is rpcbind's (`@/run/rpcbind.sock`), through which the
  app could list the host's registered RPC services (changing them requires
  root).
- **Services Claude starts are reachable from your LAN, but not from
  Claude.** Because the app shares the host's network, a service Claude
  starts (on any port above 1024, for example a web page on port 8000)
  listens on the host's addresses: devices on your LAN, and other apps, that
  connect to it reach it as if it were the Home Assistant machine, since the
  fence limits the connections the app opens, not connections others open to
  it. Claude itself cannot connect to it, on `127.0.0.1` or any other host
  address, because the host is fenced as a whole; add the port to
  `allowed_localhost_ports` to let Claude reach it on the loopback. Whether
  Claude starts such a service is governed by its permission prompts.
- ha-mcp's own allowlist is the only limit on what Claude can do in Home
  Assistant.
- The Claude login and the ha-mcp secret path are stored in `/data`, so in
  Home Assistant's (encrypted) backups.
- A VPN address on the host itself (for example Tailscale on the host) is
  blocked like any host address; other devices on the VPN stay reachable.
- The firewall table stays in the host's firewall after the app stops (the
  app has no way to run cleanup on the host when it stops). All its rules
  match only this app's container, its sockets and its connections, so the
  leftover table does nothing once the container is gone; it is replaced at
  the next start and disappears at the next reboot. To remove it by hand, run
  `nft delete table inet fence_<full slug>` on the host.
- Remote Control is a research preview and only works while the session
  runs.
- Claude Code updates itself from Anthropic's download servers; Claude's user
  owns its installed versions, so Claude could change its own program. That
  is no more than it could already do with its shell (for example install
  another copy), so the firewall, the unprivileged user and Home Assistant's
  own controls remain the boundaries, not Claude's settings.
