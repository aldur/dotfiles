# Agent sandbox

`agent-sandbox` runs a command in `bubblewrap` on Linux. The command sees a
new filesystem that contains only the paths listed in this document. The
rest of the host is not visible.

```sh
agent-sandbox --profile claude -- claude
agent-sandbox --profile codex -- codex
agent-sandbox --profile pi -- pi
agent-sandbox --workspace ~/Work/project --ro ~/Documents/reference --rw ~/Work/library -- bash
```

| Option | Effect |
| --- | --- |
| `--profile NAME` | Mount the state of `codex`, `claude` or `pi`. The default has no agent state. |
| `--workspace DIR` | The writable project directory. Default: the current directory. |
| `--ro PATH` | Also mount this file or directory, read-only. Repeatable. |
| `--rw PATH` | Also mount this file or directory, writable. Repeatable. |
| `--env NAME` | Also pass this environment variable. Repeatable. |
| `--no-syd` | Disable Syd for one launch. This permits new nested repositories and agent settings. |
| `--no-syd --git-write` | Also permit changes to existing Git metadata. |
| `--kvm` | Give the agent and its Nix builds access to `/dev/kvm`. |
| `--tun` | Forward `/dev/net/tun` for nested private networks. |
| `--vsock` | Forward `/dev/vhost-vsock` for VM communication. |
| `--gpu` | Forward `/dev/dri/renderD128` for GPU rendering. |
| `--docker` | Expose the current user's rootless Docker socket and set `DOCKER_HOST`. |
| `--journal` | Mount host systemd journal files read-only for `journalctl`. |
| `--hide PATH` | Show this existing file or directory empty. Repeatable. |
| `--allow-host NAME` | Allow TCP port 443 to this host for one session, including private addresses. |
| `--network private\|internet\|host` | Override the profile network mode. The default is `internet`. |

Repeat `--profile` to combine grants and host lists. All processes can
read and change the credentials and sessions of each selected agent.
The most restrictive network mode applies unless you use `--network`.

Private mode permits TCP port 443 to the provider and development sites
in [package.nix](package.nix). Set `allowedHosts` to replace the full list.
Use `[]` to block outbound connections. The launcher resolves names once.
Other sites on the same addresses can receive traffic.

```nix
programs.aldur.codex.sandbox = {
  network = "private";
  allowedHosts = [ "api.openai.com" "chatgpt.com" "auth.openai.com" ];
};
```

Use the same options under `programs.aldur.claude-code.sandbox` or
Home Manager's `programs.pi.sandbox`.

The default `internet` mode allows public destinations and DNS. Both modes
isolate loopback and block private address ranges, including Tailscale IPv4
and IPv6. They require `pasta`, TUN and nftables. Setup errors stop the launch.
Use `--allow-host "$REVIEW_HOST"` in either mode. The launcher resolves
the name once. All sites on the same addresses share the grant. Keep
the name outside the repository. Processes can see it in arguments.
The rules do not filter host services reached through Unix sockets.
`--network host` removes network isolation.

Device access is off by default. Each device flag requires read and write
access on the host. For example, use
`agent-sandbox --kvm -- nix run .#test.driverInteractive`.

Use `--vsock` only for trusted VMs. A guest can reach host vsock services
even with private networking.

`--gpu` also mounts the GPU's sysfs device directory and the NixOS Vulkan
manifests in `/run/opengl-driver/share/vulkan/icd.d` read-only. Other render
nodes and display devices stay hidden.

Use `--tun` when a command must create a nested private network. This mounts
`/dev/net/tun` as a device.

Use `--journal` to read host logs with `journalctl`, including system and user
unit logs. It mounts `/var/log/journal`, `/run/log/journal` and `/etc/machine-id`
read-only when present. Host file permissions still apply. Journal and system
bus sockets remain hidden. To enable this for an agent's profile, set
`programs.aldur.codex.sandbox.allowJournal = true;` or
`programs.aldur.claude-code.sandbox.allowJournal = true;`.

Docker access is off by default, including rootless Docker. Use `--docker`
for one launch, or enable it in an agent's configuration:

```nix
programs.aldur.codex.sandbox.allowDocker = true;
programs.aldur.claude-code.sandbox.allowDocker = true;
```

The launcher uses `DOCKER_HOST` when set. Otherwise, it uses
`$XDG_RUNTIME_DIR/docker.sock`. There is no fallback to system Docker.
The socket must exist, belong to the current non-root user, and be writable.
The launcher checks that the connected daemon has the same user ID and
reports rootless mode. Rootful Docker is rejected, regardless of the socket's
name. Only local Unix sockets are supported. If `DOCKER_CONTEXT` is set,
unset it and select the socket with `DOCKER_HOST`. Docker contexts and
registry credentials from `~/.docker` are not copied into the sandbox.

Inside the sandbox, `DOCKER_HOST` points to the forwarded socket. Rootless
Docker runs outside the sandbox and can access host files with the host
user's permissions. The workspace limits do not apply to Docker.

Each path must exist. The launcher refuses large grants such as `/`, `/home`,
your home directory, `/persist`, `/tmp`, `/nix` and `/etc`. It checks the
real path behind a symlink. It applies read-only mounts after writable
mounts, so a `--ro` path inside a writable directory stays read-only.

## Goal

An agent that works on project A must not change the files the host runs
later, such as Git hooks and shell configuration. It must not change
project B.

Treat the workspace and session history as untrusted. Stop writers and
review the source before host execution. For unfamiliar code, run
`agent-sandbox -- bash` without an agent profile.

The sandbox trusts the kernel, Bubblewrap, Syd, Nix, the launcher and other
host processes. Extra grants and the two Git exceptions reduce protection.

## What the command sees

- **Filesystem.** The private root and home use tmpfs. Each launch uses
  separate directories on the host `/tmp` filesystem for `/tmp`, `/var/tmp`
  and `~/.cache`. The launcher removes them on exit or at the next launch
  after a forced stop.
- **Read-only.** The Nix profiles, `~/.local/bin`, some `/etc` files (users,
  hosts, DNS, TLS, Nix), and the Git, fish and direnv configuration.
  `/etc/passwd` and `/etc/group` are private copies that survive host rebuilds.
  Host account changes take effect on the next sandbox launch.
- **Writable.** The workspace, the `--rw` grants and session history. These
  are the real host directories. Changes stay after the sandbox exits.
- **Environment.** Only `PATH`, `EDITOR`, `VISUAL`, terminal, locale, TLS and
  `nix-ld` variables pass, plus the `--env` names and the profile allowlist.
  `TMUX_PANE` preserves tmux detection, including Codex's recovery from missed
  resize notifications. The `TMUX` socket address is excluded and the host
  tmux socket remains inaccessible.
  `HOME`, `TMPDIR`, `XDG_*`, `SHELL` and `GNUPGHOME` point into the sandbox.
  Bubblewrap itself starts with an empty environment, so its PID-1 supervisor
  does not expose inherited host variables through `/proc/1/environ`.
- **Nix.** With a store database, the first connection starts a private Nix
  daemon without privileges. It has a copy of the database, a writable store
  overlay and the same network policy. It cannot see the workspace. The
  client sends inputs through `/run/agent-nix.sock` and reads the store.
  The host daemon socket stays outside. Builds use the Nix sandbox.
  Use `nix build --no-link` to avoid stale links on the host.
  The host keeps launch inputs until the session ends. After the first Nix
  request, it also keeps all paths in the database copy. Garbage collection
  can still remove newer paths.
  Without a database, only the read-only store is available.
- **Services.** A session bus proxy that reaches only the listed bus names
  (`extraDbusTalk`). Selected sockets from the runtime directory
  (`extraRuntimeDirAllowlist`).
  The Docker socket when enabled (`allowDocker` or `--docker`).
- **Isolation.** Own user, PID, IPC and UTS namespaces. Syd uses
  `CAP_SYS_PTRACE` in the private user namespace. The client has no
  effective capabilities. A seccomp filter denies terminal input injection, foreground-terminal
  reassignment and operations on the inherited process group. The command
  keeps the controlling terminal, so it receives `SIGWINCH` on resize. Open
  files of the parent shell are closed. The sandbox stops when the launcher
  stops. Terminal output is not filtered.
  With a terminal, the launcher saves Syd diagnostics in the private scratch
  directory until exit. It prints them if the command fails.
- **Network.** Internet access by default through `pasta`.
  `--network host` shares the host network. The network supervisor stops
  the helper and its children when the launcher exits.

## Nix build reuse

All workspaces for one user share a Nix build store at
`~/.cache/nix/agent-sandbox`. The `--rw` and `--ro` grants do not change
the store. Agents can reuse outputs offline. Other projects can read
sources and outputs in the store. Session history stays separate.

Each launch has a private daemon and a temporary store overlay. After
the daemon stops, the launcher removes the overlay in the background.
If cleanup stops early, the next exit starts it again. Only the private
daemon trusts unsigned outputs from the shared store.
Builds in the overlay and evaluations with `--store-seed` do not add
outputs to the shared store.

The host does not collect this store. The private daemon checks free space
at startup and every 10 seconds. Below 8 GiB, Nix removes unused paths
to recover up to 16 GiB of free space. If space stays low, Nix waits for
a further 3% decrease before it tries again.

## Protected Git metadata

Syd blocks writes to `.git` at any depth, including new names. Bubblewrap
mounts existing metadata and hard links read-only. The launcher reserves
missing names at grant roots until the last sandbox exits.

Nested repositories and submodules appear empty. Use `--ro DIR` or
`--rw DIR` to include one. A Git pointer cannot add a mount. For linked
worktrees, grant the common Git directory with `--ro /path/to/repo/.git`.

Syd requires a fixed filesystem root. Use `--no-syd` only for trusted tools
that must change it, such as a second Bubblewrap. Nix builds need no
exception. If Syd cannot start, the launch fails. Use `--no-syd --git-write`
to permit writes to existing Git metadata, including hooks and configuration.
The Linux home session overrides Git hooks and file system monitors.

The shared Lazygit package ignores automatically discovered repository and
parent-directory configuration (`.lazygit.yml` and `.git/lazygit.yml`). User
configuration and explicitly selected config files still load and hot-reload.
This applies to terminal and LazyVim launches, without patching LazyVim.
The sandbox therefore treats `.lazygit.yml` as an ordinary project file and
never creates a placeholder for it. Unpatched Lazygit binaries do not have
this protection. See [the patch](../../../overlays/overrides/lazygit-user-config-only.patch).

## Project configuration

Agents can edit `AGENTS.md`, `AGENTS.override.md`, `CLAUDE.md` and
`CLAUDE.local.md` in the workspace. Use `--ro PATH` to protect a file.
With `--no-syd`, these files have the same protection as project settings.

Syd blocks the creation of `.mcp.json`, `.agents`, `.claude`, `.codex` and
`.pi` at any depth. The launcher mounts existing settings read-only.
The launcher reserves missing directories at writable roots and nested Git
repositories until the last session exits. With `--no-syd`, it reserves a
missing `.mcp.json` with an empty server list. New settings can then appear
elsewhere. Review instructions and scripts that hooks call before you
trust a project.

## Agent state

Each agent module builds a `managedHome` for the sandbox and the evaluation
harness. Home Manager links its skill tree. Settings,
instructions and skill trees are read-only. Move local skill directories
aside before Home Manager links the trees at `~/.agents/skills`,
`~/.claude/skills` and `~/.pi/agent/skills`.

Each launch gets a temporary agent directory. Only these session
directories persist by default.

- Codex uses `~/.codex/{sessions,archived_sessions}`.
- Claude uses `~/.claude/{sessions,projects}`. The launcher disables auto
  memory because Claude stores it under `projects`.
- Pi uses `sessions` under `PI_CODING_AGENT_DIR` or `~/.pi/agent`.

Codex keeps SQLite state under `sessions/.sqlite` to avoid indexing the
same transcripts at each launch. Each workspace has its own prompt history,
session index, thread locks and model cache. Ctrl-P recalls prompts from
that workspace.
With an API key, Codex uses the bundled model list. To request the live
list, use `codex-yolo -- -c features.api_key_model_discovery=true`.
Diagnostic logs stay temporary.

Each host directory has a subdirectory per workspace. Its name is the
SHA-256 hash of the resolved workspace path. The client sees only that
subdirectory. Old unscoped sessions stay on disk outside the sandbox.

To copy old Claude, Codex and Pi transcripts, stop writers first. On the
host, run `python3 -I modules/home/agent-sandbox/migrate-history.py` from
the dotfiles repository. Check the recorded working directories. Add
`--apply` to copy. Append workspace paths to limit either operation.
The tool keeps originals and skips existing files.

The client and its subprocesses can read and change credentials. The
launcher seeds `auth.json` or Claude's `.credentials.json` from the host.
At exit it saves changes in `.agent-sandbox-auth.json` in the agent
directory. On read-only homes, put the login file in the agent directory's
`.sandbox-auth/` subdirectory. The launcher saves updates there too.

Concurrent clients of the same agent share a sandbox login in
`.sandbox-logins/` next to the host login file. The last client saves
the login at exit. When the launcher detects a different host login,
it discards the previous sandbox login. Open sessions can continue,
but the launcher discards their changes at exit. If updates conflict,
the launcher keeps the first result and reports an error.

If a stopped client left incomplete JSON, the launcher restores the
last saved login after all clients exit.

`codex-yolo` and `claude-yolo` run OAuth startup checks one client at a
time. On a terminal, `codex-yolo` runs the startup check in a separate
sandbox session. A second check lets Codex retry a failed refresh.
If you close the terminal or press Ctrl-C during the checks, the client
can finish saving the response before the launcher exits.

Claude uses `CLAUDE_SECURESTORAGE_CONFIG_DIR` to share credentials and
refresh locks during a session. Each session has a private
`CLAUDE_CONFIG_DIR` for settings and workspace trust.

The system and updated Pi clients use `PI_SANDBOX_AUTH_FILE` to put the
refresh lock next to the shared file. If you installed Pi with an older
launcher, run `pi-yolo update` again after you switch to the new launcher.

A forced stop during a refresh can require a new login. Token rotation
can invalidate the host login.

Treat session data and workspace files as untrusted. These directories
are writable. Project instructions and hooks can affect later runs.

## Direnv

Direnv approvals and caches live in the sandbox home. The launcher refuses
to mount the host direnv state writable, also through a `/persist` path.
See the [direnv policy](../../shared/programs/direnv/README.md).

## Configuration

Set `filesystem.readOnlyPaths` and `filesystem.readWritePaths` under
`programs.aldur.codex.sandbox`, `programs.aldur.claude-code.sandbox` or
`programs.pi.sandbox`. Use strings to keep file contents out of the Nix store.
The other options are `network`, `allowDocker`,
`allowJournal`, `extraEnvironmentAllowlist`, `extraRuntimeDirAllowlist` and
`extraDbusTalk`.
See [options.nix](options.nix).

Code: mount defaults in [package.nix](package.nix), argument parsing and the
`bwrap` command line in [agent-sandbox.sh](agent-sandbox.sh), agent state
and project protection in [launch.py](launch.py).

## Tests

`agent-sandbox-transport` compares files in each agent directory before and
after real model turns against a local provider. Review new paths in
[tests/transport.py](tests/transport.py) on upgrades. Only change persistence
in [launch.py](launch.py) if a later launch needs the data.

`agent-sandbox.tests.store` checks daemon startup, garbage collection,
concurrent builds and offline reuse across workspaces.

`agent-sandbox-network` runs in a disposable VM, with software emulation when
KVM is unavailable. It checks DNS, outbound HTTP to
a separate network, port isolation, an allowed Unix activity socket, exit
status, and cleanup after normal exit, TERM and KILL. It uses no public
endpoint. Test application hooks separately on each host.

`pi-model-relay` checks concurrent private relays, large responses, stdin,
exit status and cleanup without TUN or external network access.

```sh
nix build --no-link -L .#checks.x86_64-linux.agent-sandbox
```

This check runs in CI on Linux (replace `x86_64-linux` with
`aarch64-linux` on ARM). It uses a disposable synthetic host.

- `agent-sandbox` covers mounts, environment, open files, seccomp, the bus
  proxy, journal access, Git metadata protection, private settings and
  direnv, with and without `/persist`.
