# Claude Sandbox

A Docker-based development environment for Windows and Linux that provides isolated, SSH-accessible workspaces for [Claude Code](https://docs.anthropic.com/en/docs/claude-code). Each sandbox runs in its own container with a restrictive network gateway that only allows traffic to Anthropic services and explicitly whitelisted services, keeping your development environment secure by default.

## Key Features

### Security
- **File system** — Only your project directory is bind-mounted into the container. Claude can read and write files there but has no access to the rest of your host filesystem, unless you explicitly add more directories with [`-Mount`](#mounting-directories).
- **Networking** — All outbound traffic is routed through an iptables gateway with DNS-based filtering. Only Anthropic domains necessary for Claude Code and specifically specified domains whitelisted for the development environment are allowed. Services on your other Docker networks can be reached by attaching the gateway to them with [`-Network`](#reaching-other-docker-networks).

### Convenience
- **Remote access** — Connect from anywhere with your phone or other device.
- **Session management** - Uses tmux for session management, so reconnect and resume where you left off.
- **Sandbox picker** — A single SSH entry point that presents all available sandboxes.

### **Flexibility**
- **Multiple environments** — Pre-built configurations for working with .NET, Node.js, and PHP. Add new ones with a minimal `compose.yml` and a couple setup scripts.
- **Multiple accounts** — Launch Claude under any of several Claude accounts (one per employer, say) from the same sandbox.


> **NOTE:** These instances should not be directly exposed to the public internet. See [Remote Access](#remote-access) for connecting from other devices.

## Architecture

```
  SSH (port 22000)        ┌─────────────────────────────┐
  ──────────────────────► │  Picker                     │
                          └────────────┬────────────────┘
                                   SSH │
                                       ▼
  SSH (port 22001-22999)  ┌────────────────────────────┐
  ──────────────────────► │  Gateway                   │
                          │  (iptables + DNSmasq)      │
                          └───┬─────────────────────┬──┘
                          SSH │         ▲     HTTPS │
                              ▼   HTTPS │           ▼
                          ┌─────────────┴──┐    Whitelisted
                          │  Claude Code   │    services only
                          │  tmux          │
                          └────────────────┘
```

Each project has two containers:

- **Gateway** -- iptables-based network gateway + DNSmasq DNS server. All outbound traffic from the sandbox is routed through this gateway, which only allows HTTPS connections to Anthropic-owned domains by default.
- **Claude** -- The development container. Runs SSH, tmux, and Claude Code. Your project directory is bind-mounted at `/workspace`, alongside any other directories you [mount](#mounting-directories).

Additionally, there is a lightweight management container that discovers all running and stopped sandboxes via the Docker socket. It provides a single SSH entry point (port 22000) with an interactive menu for selecting and connecting to sandboxes. It's started automatically alongside any sandbox.

## Prerequisites

- **Windows 10/11** with PowerShell 5.0+, or **Linux** with bash and `jq` (`run.sh` refuses to start without it)
- **Docker** -- Docker Desktop on Windows, Docker Engine plus the Compose plugin on Linux
- **SSH client** (built-in on modern Windows and on most Linux distributions)
- **SSH key pair** for authentication (see [SSH Authentication](#ssh-authentication))

## Installation

1. Clone the repository:

   ```bash
   git clone <repo-url>
   cd claude-sandbox
   ```

2. Run the installer for your platform to add the `claude-sandbox` command to your PATH:

   ```powershell
   .\install.ps1     # Windows
   ```

   ```bash
   ./install.sh      # Linux
   ```

   Both create a wrapper script in `~\.local\bin` (`~/.local/bin` on Linux) and register tab completion. `install.ps1` adds the directory to your user PATH and sources the completer from your PowerShell profile; `install.sh` appends both to `~/.bashrc` (or `~/.zshrc`).

3. Restart your terminal so the PATH change takes effect.

Both wrappers are generated from the CLI's current options -- `install.ps1` copies the parameter declarations out of `run.ps1`, and `install.sh` writes a bash completion function listing the long flags -- so re-run the installer after pulling a version that adds new options. Otherwise the Windows wrapper rejects them as unknown, and Linux completion won't offer them.

## Usage

### Launching a sandbox

```powershell
claude-sandbox [-Start] [-Environment <name>] [-WorkDir <path>] [-SshPort <port>] [-Mount <spec>[,<spec>...]]
claude-sandbox -Restart [-Environment <name>] [-SshPort <port>]
claude-sandbox -Rebuild [-NoCache] [-Environment <name>] [-WorkDir <path>] [-SshPort <port>]
claude-sandbox -Connect [-Environment <name>]
claude-sandbox -UpdateClaude [-Environment <name>]
claude-sandbox -AllowDomain <domain>[,<domain>...] [-Environment <name>]
claude-sandbox -ListDomains [-Environment <name>]
claude-sandbox -RemoveMount <container-path>[,<path>...] [-Environment <name>]
claude-sandbox -ListMounts [-Environment <name>]
claude-sandbox -Network <name>[,<name>...] [-Environment <name>]
claude-sandbox -RemoveNetwork <name>[,<name>...] [-Environment <name>]
claude-sandbox -ListNetworks [-Environment <name>]
claude-sandbox -Launcher <spec>[,<spec>...] [-Environment <name>]
claude-sandbox -RemoveLauncher <label>[,<label>...] [-Environment <name>]
claude-sandbox -ListLaunchers [-Environment <name>]
claude-sandbox -AddAccount <name> [-Environment <name>]
claude-sandbox -RemoveAccount <name>[,<name>...] [-Environment <name>]
claude-sandbox -ListAccounts [-Environment <name>]
claude-sandbox -Picker
claude-sandbox -CopySshKeys
claude-sandbox -AddFirewallRule [-Environment <name>]
```

**Commands** (mutually exclusive, default: `-Start`):

| Command            | Description                                           |
|--------------------|-------------------------------------------------------|
| `-Start`           | Start the sandbox (build if necessary)                |
| `-Restart`         | Stop and restart the container                        |
| `-Rebuild`         | Force rebuild the container image                     |
| `-NoCache`         | With `-Rebuild`, build without the Docker layer cache |
| `-Connect`         | SSH into the container                                |
| `-UpdateClaude`    | Update Claude Code in place in the persistent home volume (no image rebuild) |
| `-AllowDomain`     | Allow domains or IPv4 addresses through the gateway of a running sandbox (see [below](#network-security)) |
| `-ListDomains`     | Print the domains the running sandbox's gateway currently allows |
| `-ListMounts`      | Print the directories mounted into this sandbox (see [below](#mounting-directories)) |
| `-ListNetworks`    | Print the external Docker networks this sandbox can reach (see [below](#reaching-other-docker-networks)) |
| `-ListLaunchers`   | Print the tmux status bar launch targets (see [below](#launch-targets)) |
| `-AddAccount`      | Add a Claude account to launch under (see [below](#multiple-accounts)) |
| `-RemoveAccount`   | Remove accounts by name                               |
| `-ListAccounts`    | Print the accounts Claude can be launched under       |
| `-Picker`          | Open the sandbox picker (interactive menu)            |
| `-CopySshKeys`     | Import SSH keys from `~/.ssh` (see [below](#ssh-authentication)) |
| `-AddFirewallRule` | Open SSH ports (sandbox + picker) in Windows Firewall (Windows only; requests elevation) |

**Options:**

| Option          | Description                                           |
|-----------------|-------------------------------------------------------|
| `-Environment`  | Runtime environment (inferred if only one exists for directory) |
| `-WorkDir`       | Workspace directory; seeded as the `/workspace` mount on first launch (default: current directory) |
| `-SshPort`      | SSH port on the host (default: auto-assigned, range 22001-22999) |
| `-Mount`        | Directory to mount: `<host-path>:<container-path>[:ro]` (see [below](#mounting-directories)) |
| `-RemoveMount`  | Drop a mount by its container path, `/workspace` included |
| `-Network`      | External Docker network to reach, by name (see [below](#reaching-other-docker-networks)) |
| `-RemoveNetwork` | Drop a network by name                               |
| `-Launcher`     | Status bar launch target: `<label>=<container-path>[:key=<k>]` (see [below](#launch-targets)) |
| `-RemoveLauncher` | Drop a launch target by its label                   |

**On Linux** the same commands are long flags in kebab case -- `claude-sandbox --start --environment base --workdir /srv/myapp`, `--update-claude`, `--list-domains`, and so on. Two differences beyond the spelling: the options that take a list are **repeatable** rather than comma-separated (`--mount`, `--remove-mount`, `--network`, `--remove-network`, `--launcher`, `--remove-launcher`, `--remove-account`; `--allow-domain` accepts either), and there is no `--add-firewall-rule` -- open the ports with your own firewall tool (`sudo ufw allow 22000/tcp`). On both platforms, running `claude-sandbox` where no environment can be inferred prints the full flag list.

If you've previously launched a sandbox for a directory and there is only one environment associated with it, you can omit `-Environment` and it will be inferred automatically.

If multiple environments have been used with the same directory, you'll be prompted to specify which one.

Examples:

```powershell
cd D:\dev\my-dotnet-solution

# Build a .NET sandbox
claude-sandbox -Environment dotnet

# Import public SSH keys from ~/.ssh
claude-sandbox -CopySshKeys

# Connect to a running sandbox
claude-sandbox -Connect

# Open Windows Firewall for remote access (requests elevation)
claude-sandbox -AddFirewallRule

# Restart a running sandbox
claude-sandbox -Restart
```

### Mounting directories

Each instance has a **mount list**, and `-WorkDir` is simply its first entry: on an instance's first launch the workspace directory is seeded into the list as `/workspace`. From then on it is an ordinary mount that can be repointed or removed like any other. `-Mount` takes one `<host-path>:<container-path>[:ro]` spec per directory:

```powershell
# A shared library checked out next to the project
claude-sandbox -Mount D:\dev\shared-lib:/shared

# Several at once; :ro makes the mount read-only
claude-sandbox -Mount D:\dev\shared-lib:/shared,D:\docs\reference:/reference:ro

# Inspect and drop mounts (by container path)
claude-sandbox -ListMounts
claude-sandbox -RemoveMount /reference

# The workspace is not special: repoint it, drop it, or put it back
claude-sandbox -Mount D:\dev\other-repo:/workspace
claude-sandbox -RemoveMount /workspace
claude-sandbox -Mount .:/workspace
```

- The host path must already exist -- it is never created for you, which would otherwise leave a root-owned empty directory behind. Relative paths are resolved against the current directory. The container path must be absolute, and cannot shadow a path the sandbox needs for itself (`/home/claude`, `/opt/sandbox`, `/init.sh`, ...).
- Mounts belong to the **instance** (workspace + environment), not to the environment, so two sandboxes of the same environment can mount different things. They are recorded in `~\.claude-sandbox\<instance-name>\.claude-sandbox.json` and applied through a generated Compose override (`mounts.compose.yml`) in the same directory, so they survive `-Restart` and `-Rebuild`.
- Adding or removing a mount on a **running** sandbox recreates the sandbox container, because Docker fixes a container's mounts at creation. Running tmux sessions are lost; the gateway and the persistent home volume are untouched. Mounting the same thing again is a no-op and does not recreate anything.
- Re-mounting a container path that is already in use replaces that entry, so `-Mount D:\other:/shared` repoints `/shared`.
- `-WorkDir` seeds `/workspace` **once**, when the instance's mount list is first created. Removing `/workspace` therefore sticks -- later launches from the same directory will not silently put it back. The instance is still named after `-WorkDir` either way, since the instance name is a hash of that path plus the environment. With no `/workspace` mount the container falls back to the empty `/workspace` directory in the image, which the `claude` user owns, so shells and tmux still start there.

> **Warning:** every mount is host filesystem access granted to an AI agent, with your user's permissions. Mount the narrowest directory that does the job, prefer `:ro` for anything the sandbox only needs to read, and avoid mounting whole drives or your home directory.

#### Mounting from a WSL distro

Give the directory's `\\wsl.localhost` path, the one Explorer shows. It mounts the distro's own ext4 filesystem directly, which is much faster than a Windows path, and it doesn't need Docker Desktop's WSL integration.

```powershell
claude-sandbox -Mount \\wsl.localhost\mydistro\srv\dev\myapp:/workspace
```

- `\\wsl$\mydistro\...` and forward slashes work too.
- Every time it starts the sandbox, `claude-sandbox` runs `wsl.exe -d <distro> -u root` and bind-mounts the directory onto `/mnt/wsl/claude-sandbox/` in the distro. That directory is shared by every WSL2 distro and Docker's VM, so Docker can mount it from there. The distro starts if it isn't running, and nothing needs setting up inside it.
- The start stops with an error if the directory doesn't exist or the bind doesn't take. It never starts the sandbox with an empty mount in place of your files.
- Don't make your own bind under `/mnt/wsl` permanent through `/etc/fstab`. At boot it can run before WSL mounts `/mnt/wsl`, which then hides it.
- Files keep their Linux owners, so the distro user should be uid 1000, matching the sandbox's `claude` user.
- A `/`-rooted source, such as `/run/desktop/mnt/host/wsl/...`, is still accepted as a raw path inside Docker's VM. `claude-sandbox` doesn't check or bind it.

On Linux, `--mount` and `--remove-mount` are repeatable rather than comma-separated:

```bash
claude-sandbox --mount /srv/shared-lib:/shared --mount /srv/docs:/reference:ro
claude-sandbox --list-mounts
claude-sandbox --remove-mount /reference
```

### Launch targets

The `c:+Claude` button in the tmux status bar (and `Ctrl-b c`) opens a Claude Code window at one of the sandbox's **launch targets**. By default there is one per mount, labelled after the container path, so a sandbox with `/workspace` and `/docs` mounted offers both:

```powershell
claude-sandbox -ListLaunchers
# 1  Workspace -> /workspace
# 2  Docs -> /docs
# b  Bash
```

With a single target the button launches it straight away. With more than one it opens a menu, and each entry gets a shortcut key -- `1`-`9` in order, then unused letters, with `b` reserved for the Bash entry.

Use `-Launcher <label>=<container-path>` to name the targets yourself. The path is a path **inside** the container, so it can be any subdirectory of a mount, and the label is what appears in the menu and becomes the tmux window name:

```powershell
claude-sandbox -Launcher "Frontend=/workspace/web"
claude-sandbox -Launcher "API=/workspace/api","Docs=/workspace/docs"

# Pin a shortcut key instead of taking the auto-assigned one
claude-sandbox -Launcher "Frontend=/workspace/web:key=f"

claude-sandbox -RemoveLauncher Docs
```

- The **first** `-Launcher` on an instance replaces the mount-derived list, rather than adding to it -- so `-Launcher "API=/workspace/api"` on a fresh sandbox leaves `API` as the only target. Later `-Launcher` calls add to the list, or replace the entry with the same label.
- Once the list is explicit it stays explicit: adding a mount no longer adds a launch target. `-RemoveLauncher` on a still-derived list freezes it first, so the removal sticks.
- Launch targets belong to the **instance**, alongside its mounts, and are recorded in `~\.claude-sandbox\<instance-name>\.claude-sandbox.json`. They are written out as `launchers.conf` in the same directory and read by the container on every button press, so unlike a mount change they take effect without recreating anything -- but a session that is already open keeps the windows it has.
- The first target is also where your login shell and the tmux session's first window start, replacing the previous hardcoded `/workspace`.
- A target whose directory does not exist in the container falls back to `/home/claude` rather than failing.

On Linux, `--launcher` and `--remove-launcher` are repeatable rather than comma-separated:

```bash
claude-sandbox --launcher "Frontend=/workspace/web" --launcher "API=/workspace/api:key=a"
claude-sandbox --list-launchers
claude-sandbox --remove-launcher API
```

### Multiple accounts

A sandbox can launch Claude under several Claude subscription accounts -- one per employer plus a personal one, say. Each account is a long-lived token from `claude setup-token`, and launching under it sets `CLAUDE_CODE_OAUTH_TOKEN`. Everything else is shared: settings, plugins, history and memory are the sandbox's one `~/.claude`.

```powershell
claude-sandbox -AddAccount fivetwo
# Paste a token from 'claude setup-token', or press Enter to run it in the sandbox now.

claude-sandbox -ListAccounts
claude-sandbox -RemoveAccount fivetwo
```

Pressing Enter runs `claude setup-token` inside the sandbox (starting it if needed): sign in to the account in your browser, then paste the token it prints. A token already made elsewhere -- for another sandbox, say -- can be pasted directly instead, and the sandbox does not need to be running for that.

Once a sandbox has accounts, Claude always runs under one of them:

- With **several**, picking a launch target opens a second menu of accounts beside the first; with one launch target the button opens the account menu directly. The first window of a new tmux session asks in the terminal instead.
- With **one**, it is used without asking.
- With **none**, Claude uses the sandbox's own `/login`, as before.

Windows are named `<label>@<account>`, so the status bar shows which account each one is. In a Bash window, `claude-as <account> [claude args...]` starts Claude under an account by hand (`claude-as` alone asks); plain `claude` still uses the `/login`.

Accounts are per instance: tokens are stored in `~\.claude-sandbox\<instance-name>\accounts\<name>.token` and mounted read-only into the container, so an account added or removed takes effect on the next launch without recreating anything. A sandbox built before accounts existed needs one `-Rebuild` to pick up `claude-as` and the mount. Tokens last about a year; when one expires, `-AddAccount` the same name again to replace it.

On Linux the flags are `--add-account`, `--remove-account` (repeatable) and `--list-accounts`.

### SSH authentication

Password authentication is disabled. All sandbox containers share a single authorized keys file at `~\.claude-sandbox\authorized_keys`. Add one public key per line. Changes take effect immediately on the next SSH connection -- no container restart required.

**Option 1: Manual setup**

Create the file and add your public key(s):

```powershell
mkdir ~\.claude-sandbox -Force
copy ~/.ssh/id_ed25519.pub ~/.claude-sandbox/authorized_keys
```

If you don't have an SSH key pair, generate one first:

```powershell
ssh-keygen -t ed25519
```

**Option 2: Import from `~/.ssh`**

The `-CopySshKeys` flag collects all public keys (`~/.ssh/*.pub`) and authorized keys (`~/.ssh/authorized_keys`) from your host into `~\.claude-sandbox\authorized_keys`:

```powershell
claude-sandbox -Environment base -CopySshKeys
```

This can be run at any time, including against already-running sandboxes, to refresh the keys.

The picker also keeps its own key in this file (tagged `claude-sandbox-picker`) so it can SSH into sandboxes on your behalf. It replaces that entry on every start, so stale picker keys don't accumulate.

**Host keys:** each sandbox and the picker keep their sshd host keys in a persistent volume (`ssh-host-keys`), generated on first start. They survive `-Restart` and `-Rebuild`, so your clients' `known_hosts` entries stay valid — important for remote devices, which the CLI can't fix up the way it does the local machine. A fresh host key is only issued if you delete the volume (`docker compose ... down -v`).

### Connecting via SSH

Once the sandbox is running, the script outputs two connection options:

```
  Connect directly to the sandbox:
      ssh -p <port> claude@127.0.0.1

  Connect through the sandbox picker:
      ssh -p 22000 claude@127.0.0.1
```

Use the IPv4 literal rather than `localhost`. `localhost` resolves to `::1` first, and Docker Desktop's `[::]` port bindings accept the SYN but never answer, so every connection stalls for the full TCP timeout (~21s on Windows) before falling back to IPv4.

The **sandbox picker** presents an interactive menu listing all running and stopped sandboxes. Selecting a stopped sandbox will start it automatically.

- Entries are clickable: rows highlight under the pointer, and a click connects (or `Q` quits). The number keys do the same, and are the fallback in terminals that don't report mouse input.
- Locally, open it directly with `claude-sandbox -Picker` — this runs the picker natively on the host (no SSH, no container round-trip).
- It is a full-screen TUI, so it needs a terminal. Over SSH, ask for one with `-t` (`ssh -t <host> claude-sandbox -Picker`) or log in and run it there — a plain `ssh <host> claude-sandbox -Picker` gets pipes instead of a console and exits with an error.
- A container-based picker is also started automatically alongside any sandbox and listens on port 22000. This is the entry point for remote access, where you only need to remember one port.

### Remote access

To connect from another device (phone, tablet, laptop), first open the firewall:

```powershell
claude-sandbox -Environment dotnet -AddFirewallRule
```

This opens ports for both the sandbox and the picker (port 22000) in Windows Firewall.

**Via the picker (recommended)** -- Connect to the picker from any device and select a sandbox from the menu:

```bash
ssh -p 22000 claude@<dev-machine-ip>
```

**Direct connection** -- Connect to a specific sandbox by port:

```bash
ssh -p <port> claude@<dev-machine-ip>
```

**SSH jump host** -- If Docker ports are not directly reachable, chain through your dev machine using `ProxyJump`. This requires the OpenSSH server to be running on your Windows machine. To enable it (from an elevated PowerShell prompt):

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
Start-Service sshd
Set-Service sshd -StartupType Automatic
```

On the connecting device, add to `~/.ssh/config`:

```
Host sandbox
    HostName 127.0.0.1
    Port 22000
    User claude
    ProxyJump <user>@<dev-machine-ip>
```

Then connect with `ssh sandbox`.

### Working with tmux

When you SSH in, you're automatically attached to a tmux session. On first connect, a Claude Code window is created at the sandbox's first [launch target](#launch-targets). Windows persist across SSH disconnections, so you can reconnect and pick up where you left off.

**Creating new windows:**

| Method | Claude Code | Bash |
|--------|------------|------|
| Keyboard | `Ctrl-b c` | `Ctrl-b b` |
| Status bar | Click `c:+Claude ▾` | Click `b:+Bash` |

`c:+Claude ▾` opens a Claude Code window at a [launch target](#launch-targets). With one target it launches straight away (and the button drops its `▾`); with several it opens a menu, where each entry has its own shortcut key (`1`-`9`, then letters, `b` for Bash). The window is named after the target, so several Claude windows stay tellable apart. `b:+Bash` always opens a shell at the first target.

**Switching windows:** Click a window tab in the status bar, or use `Ctrl-b <number>`.

**Customising tmux:** The sandbox config is loaded from `/opt/sandbox/tmux.conf`, which sources `~/.tmux.conf` (or `~/.config/tmux/tmux.conf`) last, so anything you put in **your own** file overrides the defaults. Put your changes there: `~/.tmux.conf` is in the persistent home volume and survives `-Restart` and `-Rebuild`, whereas `/opt/sandbox/tmux.conf` is part of the image and is overwritten by every rebuild. tmux only reads its config when a session is created, so run `tmux source-file /opt/sandbox/tmux.conf` to apply changes to the session you're in.

### Managing instances

Each combination of workspace path + environment name produces a **stable instance**:

- The instance name is derived from a hash, so running the same command again reconnects to the existing container.
- Per-instance state (Claude config, allowed domains, extra mounts, launch targets, account tokens) is stored in `~\.claude-sandbox\<instance-name>\`.
- Multiple sandboxes can run concurrently on different ports.

To fully remove an instance, stop the container and delete its state directory:

```powershell
docker compose -p <instance-name> down
Remove-Item -Recurse ~\.claude-sandbox\<instance-name>
```

### Chat history retention

Claude Code prunes its own session transcripts once they are older than `cleanupPeriodDays`, which defaults to **30**. Inside a sandbox those transcripts live in `~\.claude-sandbox\<instance-name>\.claude\projects\` -- the host side of the container's `~/.claude` -- and that is their only copy, so a new instance is seeded with a `settings.json` that widens the window to roughly ten years:

```json
{ "cleanupPeriodDays": 3650 }
```

The seed is written only when the file is missing, so it is a starting point rather than a policy: edit `~\.claude-sandbox\<instance-name>\.claude\settings.json` to change the retention window (or any other Claude Code setting) and your version survives `-Restart` and `-Rebuild`. Instances that already have a `settings.json` are left untouched; ones that never got one pick it up on their next launch.

### Persistent home & updating Claude

Each instance gets a **persistent home volume** (`claude-<instance-name>_claude-home`) mounted at `/home/claude`. It is seeded from the image on first launch and then survives `-Restart` and `-Rebuild`, so the Claude Code install (`~/.local`), env tooling, caches (`~/.cache`, `~/.npm`, `~/.composer`), shell history, and anything you leave in your home directory all persist. (Your `~/.claude`, `~/.claude.json`, and the workspace are host-mounted on top of the volume, exactly as before.)

Because the install persists, Claude Code is upgraded **without rebuilding the image** — every environment attempts an update on each start. The entrypoint runs `claude update` in the background just before sshd comes up, so it never delays your connection, and a failed attempt (offline host, blocked network, download hiccup) is logged and ignored rather than stopping the sandbox. The result shows up in the container log:

```powershell
docker compose -p claude-<instance-name> logs claude
# Claude Code 2.1.218 (Claude Code) — checking for updates...
# Claude Code now at 2.1.220 (Claude Code)
```

Because the update runs in the background, a session started within a few seconds of launch may still be on the previous version until the next start. To update on demand instead — and see the output directly:

```powershell
claude-sandbox -Environment base -UpdateClaude
```

This runs `claude update` inside the instance (starting it first if needed); either way the new version is written into the volume and sticks across restarts.

> **Trade-off:** since the home volume is only seeded once, `-Rebuild` does **not** refresh home-directory content (the Claude version, `~/.local` tooling, caches). Rebuilds still refresh the OS packages and the sandbox plumbing (which lives in `/opt/sandbox`, outside the volume). To force a fresh home seeded from a newly built image, reset the volume:
>
> ```powershell
> docker compose -p claude-<instance-name> down -v   # -v also removes the home volume
> claude-sandbox -Environment <name>                 # re-seeds from the image
> ```
>
> This discards persisted home contents (including any repos cloned into `~`), so back them up first.

### Plugins

Install plugins from inside the sandbox. They persist in the instance's `~/.claude`. Most marketplaces are hosted on GitHub, so allow it first with [`-AllowDomain`](#one-sandbox-at-runtime).

## Environments

Every environment builds on the same shared base: git (from the git-core PPA), Node.js 22, tmux, sshd, Claude Code, and the `vim` and `nvim` editors. Ubuntu noble packages neovim 0.9.5; a newer one would mean adding `ppa:neovim-ppa/stable` alongside the git PPA.

### .NET (multi-SDK)

```powershell
claude-sandbox -Environment dotnet
```

- **Image:** `mcr.microsoft.com/dotnet/sdk:10.0`
- SDKs 8.0, 9.0, and 11 (preview) installed side-by-side, so `dotnet --list-sdks` reports all four
- `csharp-ls` language server installed
- Host NuGet cache (`~/.nuget/packages`) is mounted read-only and registered in `NuGet.Config` as a fallback package folder, so cached packages restore without a download; nothing is written back to the host

### PHP (multi-version)

```powershell
claude-sandbox -Environment php
```

- **Image:** `ubuntu:24.04` with PHP from Ondřej Surý’s [packages.sury.org](https://packages.sury.org/php/) (the `ondrej/php` PPA is frozen and no longer updated)
- **Versions:** `7.4`, `8.0`, `8.1`, `8.2`, `8.3`, `8.4`, `8.5`, `8.6` — all installed side by side (7.4/8.0 are EOL upstream; 8.6 is the current stable, but the default stays on 8.5)
- Extensions (every version): `xml` (dom/simplexml/xmlwriter — hard-required by PHPUnit and most frameworks), `mbstring`, `curl`, `intl`, `bcmath`, `gmp`, `zip`, `gd`, `imagick`, `tidy`, `soap`, `apcu`, `redis`, `readline`, `pcntl`, plus database drivers for MySQL (`mysqli`/`pdo_mysql`), PostgreSQL (`pgsql`/`pdo_pgsql`) and SQLite (`sqlite3`/`pdo_sqlite`). Common built-ins (`pdo`, `phar`, `tokenizer`, `fileinfo`, `ctype`, …) come with the base packages.
- Default `php` is 8.5. Call any version directly (`php8.1 script.php`), or switch the default with the `use-php` helper:

  ```bash
  use-php 7.4     # point `php` (and Composer) at 7.4 for this session
  php -v          # PHP 7.4.x ...
  use-php         # reset to the system default (8.5)
  ```

  `use-php` sets a per-user symlink in `~/.local/bin`, so no root is needed.
- Composer installed globally (runs against whichever version `php` currently points to)
- **Debugging & coverage:** `xdebug` and `pcov` are installed for every version. Xdebug is kept **off by default** (`xdebug.mode=off`) so it doesn't slow normal runs or change `var_dump`/error output — enable it per command with the `XDEBUG_MODE` env var (`XDEBUG_MODE=debug php …` to step-debug, `XDEBUG_MODE=develop` for richer errors). PHPUnit/Pest **line coverage works out of the box** via `pcov` (`--coverage-text`, `--coverage-html`) with no env var; use `XDEBUG_MODE=coverage` only if you need Xdebug's branch/path coverage.
- **Language server:** [Phpactor](https://phpactor.readthedocs.io) is installed as `phpactor` (go-to-definition, references, hover, completion, refactoring), with [PHPStan](https://phpstan.org) diagnostics wired in through it via a global `phpstan`. Drop a `phpstan.neon` into a project to get analysis; a project can override the analyzer (e.g. point at its own `vendor/bin/phpstan`) with a `.phpactor.json`.
  - **Claude Code uses it automatically.** The image ships a small Claude Code [*skills-directory plugin*](https://code.claude.com/docs/en/plugins-reference) that registers `phpactor` with Claude Code's built-in `LSP` tool, so the in-sandbox Claude gets code navigation and inline diagnostics with no setup. (Installing the binary alone is not enough — Claude Code's LSP tool is dormant until a plugin declares the server. The plugin is staged in the image and seeded into `~/.claude/skills/` by the entrypoint at startup, because `~/.claude` is a mounted volume.)
  - Unlike your code, the tooling does **not** follow `use-php` — both `phpactor` and `phpstan` always run on PHP 8.5 (they need a modern PHP to run). The version PHPStan *analyzes for* is set per project in `phpstan.neon` (`parameters.phpVersion`).
- **Host Composer cache, read-only:** your host cache (`%LOCALAPPDATA%\Composer`) is mounted at `/opt/composer-cache` read-only, and `composer` runs with `COMPOSER_CACHE_DIR` pointed at it plus `COMPOSER_CACHE_READ_ONLY=1` — Composer reads a cache it cannot write only with that set, otherwise it warns "Proceeding without cache" and goes to the network. So anything you have already installed on the host installs in the sandbox with no GitHub access. Nothing new is *added* to the cache from inside the sandbox: populate it by running `composer update` on the host.
- **Allowed domains:** documentation sites for PHP and the major tools/frameworks (static analysis, testing, frameworks) plus read-only package metadata are whitelisted for this environment. See `environments/php/allowed-domains.conf` for the current list.
  - `composer install` resolves dependencies and installs anything already in the read-only host cache above, but **downloading uncached, GitHub-hosted packages will fail** — dist downloads come from GitHub (`codeload.github.com`/`api.github.com`), which is a full read/write host and is intentionally not allowlisted. Add those two domains to `environments/php/allowed-domains.conf` (and `-Rebuild`) if you need working installs of uncached packages, weighing the larger attack surface.

### Android (Kotlin + Gradle)

```powershell
claude-sandbox -Environment android
```

- **Image:** `ubuntu:24.04` with OpenJDK 21 (the default `java`, as Android Studio bundles) and 17 (found by Gradle for projects that pin `jvmToolchain(17)`)
- **Android SDK** at `/opt/android-sdk` (`ANDROID_HOME`): command-line tools, platform-tools, build-tools 36.0.0 (AGP 9.5's default), and platform `android-37.2`, the newest Android 17 release (`compileSdk { version = release(37) { minorApiLevel = 2 } }`), which current Compose libraries require. minSdk/targetSdk 36 for Android 16 needs no extra platform. `adb`, `android`, `sdkmanager`, `avdmanager` and `apkanalyzer` are on `PATH`. The SDK is owned by `claude`, so `sdkmanager` and AGP's on-demand downloads of other platforms work without root. Those downloads live in the container rather than the image, so a recreate fetches them again on the next build. There is no emulator.
- **Android CLI:** Google's agent-oriented [`android` CLI](https://d.android.com/tools/agents/android-cli) (the successor to `sdkmanager`) is initialized at build time, and its `android-cli` skill is seeded into Claude Code's skills. That gives the in-sandbox Claude project templates (`android create`), Compose `@Preview` rendering to PNG with no device (`android preview`), and screenshots, UI dumps and input on a connected phone (`android screen`/`layout`/`input`). The CLI sends usage metrics unless each command passes `--no-metrics`.
- **Language server:** JetBrains' [kotlin-lsp](https://github.com/Kotlin/kotlin-lsp) (latest release at build time, with its own JBR) is installed as `kotlin-lsp` and registered with Claude Code's `LSP` tool the same way as the php environment's Phpactor. Its Android Gradle Plugin support is experimental upstream, and it serves diagnostics only on request, so expect navigation, references and hover more than inline errors.
- **Host Gradle cache, read-only:** `%USERPROFILE%\.gradle\caches` is mounted at `/opt/gradle-ro-cache` and set as `GRADLE_RO_DEP_CACHE`, so dependencies Android Studio already fetched on the host resolve without a download. Anything else goes into the sandbox's own `~/.gradle`; nothing is written back.
- **Allowed domains:** Google Maven and SDK downloads (`dl.google.com`, `maven.google.com`), Maven Central, the Gradle plugin portal, and the Android, AOSP and Kotlin docs. **`github.com` and `release-assets.githubusercontent.com` are also allowed**, because `services.gradle.org` redirects Gradle wrapper distributions to GitHub release assets. That makes GitHub, a read/write host, reachable from this environment.
- **Device over wireless debugging:** the sandbox runs its own adb server and connects straight to the phone, which has to be on the host's LAN. mDNS discovery does not cross the gateway, so connect by address:
  1. Give the phone a fixed address (a DHCP reservation), and turn on **Developer options → Wireless debugging**.
  2. Allow the phone's address on the instance: `claude-sandbox -AllowDomain 192.168.1.50`. This opens every port on that host, which wireless debugging needs, because its ports are random.
  3. In the sandbox, pair once with the code from **Pair device with pairing code**: `adb pair 192.168.1.50:<pairing-port> <code>`. Then connect: `adb connect 192.168.1.50:<port>`.

  The pairing key is `~/.android/adbkey` in the home volume, so the phone stays paired across `-Restart` and `-Rebuild`. The connect port changes whenever wireless debugging restarts, so repeat `adb connect` after that. Once connected, `./gradlew installDebug` and `connectedAndroidTest` use it like a USB device.

### Base (Node.js 22)

```powershell
claude-sandbox -Environment base
```

- **Image:** `ubuntu:24.04` (Node.js 22 from NodeSource)
- Node.js v22 pre-installed
- No additional setup beyond the shared tooling

## Adding a new environment

1. Create a directory under `environments/`:

   ```
   environments/my-env/
   ├── compose.yml          # Required: Docker Compose overrides
   ├── setup-root.sh        # Optional: runs as root during image build
   └── setup-user.sh        # Optional: runs as claude user during image build
   ```

2. In `compose.yml`, override the base image and add any volumes:

   ```yaml
   services:
     claude:
       build:
         args:
           BASE_IMAGE: your-base-image:tag
       volumes:
         - "host-cache-path:/home/claude/.cache/tool"
   ```

3. Use `setup-root.sh` for system packages (runs as root) and `setup-user.sh` for user-level tools (runs as the `claude` user).

4. Launch it:

   ```powershell
   claude-sandbox -Environment my-env
   ```

## Network security

The gateway container routes all traffic from the sandbox through iptables. Only connections to allowed domains are forwarded; everything else is dropped.

A domain can be allowed in three places, in increasing scope: one running sandbox, one environment, or every sandbox.

### One sandbox, at runtime

`-AllowDomain` widens the allowlist of a running sandbox immediately — no rebuild, no restart:

```powershell
claude-sandbox -AllowDomain jira.example.com
claude-sandbox -AllowDomain docs.example.com,cdn.example.com
claude-sandbox -ListDomains
```

The domains are appended to `~/.claude-sandbox/<instance-name>/allowed-domains.conf`, which is bind-mounted into the gateway. The gateway then regenerates its dnsmasq ipset directives, reloads dnsmasq, and resolves each new domain so it is reachable right away; established connections are not interrupted. Because the file lives in the instance's state directory, additions persist across `-Restart` and `-Rebuild`, and apply to that sandbox only.

The sandbox itself cannot do this — it has no Docker socket and no way to reach the gateway's control surface, so widening the allowlist always requires host access.

To drop a runtime addition, delete its line from that file and `-Restart`; the gateway rebuilds its ipset from scratch on start. You can also edit the file by hand while the sandbox is stopped.

### One environment

Create an `allowed-domains.conf` in the environment's folder — the gateway bakes in `environments/` at build time and `gateway/start.sh` loads the file matching the active `SANDBOX_ENV` automatically, so no `compose.yml` mount is needed:

```
# environments/dotnet/allowed-domains.conf
api.nuget.org
globalcdn.nuget.org
```

### Every sandbox

Add them to `gateway/allowed-domains.conf`.

Environment and global lists are baked into the gateway image, so changes to either need a `-Rebuild`.

### Entry syntax

Each entry matches the apex domain **and all its subdomains** (e.g. `symfony.com` also covers `cs.symfony.com`). Full-line `#` comments and blank lines are ignored, but **inline comments are not supported** — the loader word-splits unquoted, so `php.net # docs` would treat `#` and `docs` as domains. See `environments/php/allowed-domains.conf` for a worked example.

`-AllowDomain` normalizes what you give it, so pasted URLs and wildcards work (`https://*.example.com/docs` becomes `example.com`), and rejects anything that isn't a domain.

An entry can also be a bare IPv4 address, for a LAN device with no DNS name (`-AllowDomain 192.168.1.50`, or a pasted `192.168.1.50:37123`, whose port is dropped). It goes straight into the gateway's ipset rather than through dnsmasq, and allows **every port** on that host.

> **Warning:** Each domain you add expands the attack surface of the sandbox. An AI agent with network access could exfiltrate code, secrets, or conversation context to any allowed host. Only allow domains you trust and that the environment genuinely needs. Avoid broad wildcards or general-purpose hosts (e.g. `pastebin.com`, `github.com`) unless you fully understand the risk.

### Reaching other Docker networks

An allowlist entry only helps for something the gateway can route to. A service in another Compose project — a local Gitea, a database, a staging API — is usually on its own Docker network with no public name, so allowing a domain is not enough. `-Network` attaches the **gateway** to that network by name:

```powershell
# What is on offer
docker network ls

claude-sandbox -Network gitea_gitea
claude-sandbox -ListNetworks
claude-sandbox -RemoveNetwork gitea_gitea
```

Once attached, containers on that network are reachable from the sandbox **by container name**, because the gateway's dnsmasq forwards names it does not own to Docker's own resolver, which now sees that network:

```bash
git clone http://gitea:3000/matt/myrepo.git
```

The network name is persisted in `~/.claude-sandbox/<instance-name>/.claude-sandbox.json` and applied by regenerating `networks.compose.yml` in the same directory, so it survives `-Restart` and `-Rebuild`. Attaching or detaching takes the sandbox down and back up (tmux sessions are lost): only the gateway's own attachments change, but the sandbox resolved the gateway's address once at startup, so it is restarted rather than left with a possibly stale route.

Four things worth knowing:

- **The gateway attaches, not the sandbox.** The sandbox still reaches everything through the gateway's default route, so the allowlist keeps working exactly as before and the service sees connections coming from the gateway's address. Attaching the sandbox container directly would instead let Docker re-pick its default gateway, silently routing *all* egress around the filter.
- **Joining a network allows the whole subnet.** The network's IPv4 subnet is resolved on the host and passed to the gateway, which opens `FORWARD`/`MASQUERADE` for it — there is no per-host allowlist within an attached network, since joining it is itself the opt-in. Only attach networks whose services you would let the agent talk to.
- **Sandboxes built before this feature need one `-Rebuild`.** The subnet rules live in `gateway/start.sh`, which is baked into the gateway image; until it is rebuilt the name resolves but the traffic is still rejected.
- **A deleted network is a hard failure.** Compose declares the network `external`, so if it is removed every later command for that sandbox fails until you `-RemoveNetwork` it. `-ListNetworks` prints `not found` for one that has gone.

## Project structure

```
claude-sandbox/
├── docker-compose.yml        # Main orchestration (gateway + claude services)
├── dev.compose.yml           # Dev overrides (bind-mounts runtime scripts)
├── run.ps1                   # Entry point for launching sandboxes (Windows)
├── run.sh                    # Entry point for launching sandboxes (Linux)
├── install.ps1               # CLI installation script (Windows)
├── install.sh                # CLI installation script (Linux)
├── gateway/
│   ├── Dockerfile            # Alpine-based gateway image
│   ├── dnsmasq.conf          # DNS configuration
│   ├── allowed-domains.conf  # Base domain allowlist
│   ├── allow-domain.sh       # Runtime allowlist management (installed as allow-domain)
│   └── start.sh              # Gateway container entry point
├── shared/
│   ├── Dockerfile            # Base image for all sandbox environments
│   ├── setup-root.sh         # Root-level setup (packages, sshd, user creation)
│   ├── setup-user.sh         # User-level setup (bashrc source line, Claude Code install)
│   ├── config/
│   │   ├── tmux.conf         # Tmux config (installed to /opt/sandbox/tmux.conf)
│   │   └── bashrc.append     # Sandbox shell init (installed to /opt/sandbox/bashrc.sh, sourced from ~/.bashrc)
│   └── runtime/
│       ├── init.sh           # Container init (networking, drops to claude user)
│       ├── entrypoint.sh     # Container startup (Claude update, SSH, etc.)
│       ├── tmux-picker.sh    # Tmux session attach/create on SSH connect
│       ├── launcher.sh       # Status bar launch menu; creates new tmux windows
│       └── claude-as.sh      # Runs Claude under an account's token (installed as claude-as)
├── picker/
│   ├── Dockerfile            # Alpine-based picker image
│   ├── compose.yml           # Picker container orchestration
│   ├── dev.compose.yml       # Dev overrides for picker
│   ├── picker.sh             # Interactive sandbox discovery and menu (host or in-container)
│   ├── picker.ps1            # Native Windows picker (used by -Picker)
│   └── entrypoint.sh         # Injects picker SSH key into authorized_keys
└── environments/
    ├── dotnet/               # .NET multi-SDK environment
    │   ├── compose.yml
    │   ├── allowed-domains.conf   # Domains allowed for this environment only
    │   ├── setup-root.sh
    │   ├── setup-user.sh
    │   └── config/
    │       └── NuGet.Config  # Registers the host cache as a fallback package folder
    ├── android/              # Kotlin/Android SDK environment
    │   ├── compose.yml
    │   ├── allowed-domains.conf
    │   ├── setup-root.sh
    │   ├── setup-user.sh     # Runs `android init`, stages its skill
    │   └── claude-lsp-plugin.json  # Registers kotlin-lsp with Claude Code's LSP tool
    ├── php/                  # PHP multi-version environment
    │   ├── compose.yml
    │   ├── allowed-domains.conf
    │   ├── setup-root.sh
    │   ├── setup-user.sh
    │   └── claude-lsp-plugin.json  # Registers phpactor with Claude Code's LSP tool
    └── base/                 # Node.js 22 environment
        └── compose.yml
```

## Developing the sandbox

When working on the sandbox's own runtime scripts, use the hidden `-SandboxDev` flag to bind-mount them into the containers instead of using the copies baked into the images. This lets you edit scripts on the host and see changes immediately on the next connection or restart, without rebuilding.

```powershell
claude-sandbox -Environment base -SandboxDev
```

This applies dev overrides to both the sandbox (`dev.compose.yml`) and the picker (`picker/dev.compose.yml`). Use `-Rebuild` to force a full rebuild of both.

## Troubleshooting

### Container fails to start

Make sure Docker Desktop is running. Check logs with:

```powershell
docker compose -p <instance-name> logs
```

### SSH connection refused

The sandbox waits for sshd to be ready before returning, but if it times out:

1. Verify the container is running: `docker ps`
2. Check that the correct port is being used (shown in the launch output)
3. Remove stale host keys: `ssh-keygen -R "[127.0.0.1]:<port>"`

### SSH hangs for ~20 seconds before connecting

You are connecting by name. `localhost` resolves to `::1` before `127.0.0.1`, and Docker Desktop publishes on `[::]` without forwarding it, so the SYN is black-holed until TCP gives up. Connect to `127.0.0.1` explicitly, or pass `-4` to force IPv4.

### SSH "permission denied"

Verify that `~\.claude-sandbox\authorized_keys` exists and contains your public key. You can re-import keys from `~/.ssh` at any time:

```powershell
claude-sandbox -CopySshKeys
```

### Gateway blocking required traffic

If Claude Code can't reach Anthropic services, check the gateway logs:

```powershell
docker compose -p <instance-name> logs gateway
```

If a legitimate destination is being blocked, allow it on the spot:

```powershell
claude-sandbox -AllowDomain example.com
claude-sandbox -ListDomains
```

That takes effect on the running gateway and persists for that sandbox. For a permanent, wider allowance, add the domain to the environment's `allowed-domains.conf` (or `gateway/allowed-domains.conf` for every sandbox) and `-Rebuild`. See [Network security](#network-security) for the details and the attack-surface warning.

### Rebuilding from scratch

Use the `-Rebuild` flag to force a fresh image build:

```powershell
claude-sandbox -Environment base -Rebuild
```

Docker still uses the layer cache by default. To force a fully fresh build (e.g. to re-run the Claude Code installer or pick up upstream base-image changes), add `-NoCache`:

```powershell
claude-sandbox -Environment base -Rebuild -NoCache
```
