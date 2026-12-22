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
| `--git-write` | Let the command write Git metadata for this launch. Prints a warning. |
| `--kvm` | Forward `/dev/kvm` for hardware-accelerated VMs, including NixOS test drivers. |
| `--tun` | Forward `/dev/net/tun` for nested private networks. |
| `--vsock` | Forward `/dev/vhost-vsock` for VM communication. |
| `--gpu` | Forward `/dev/dri/renderD128` for GPU rendering. |
| `--docker` | Expose the current user's rootless Docker socket and set `DOCKER_HOST`. |
| `--journal` | Mount host systemd journal files read-only for `journalctl`. |
| `--hide PATH` | Show this existing file or directory empty. Repeatable. |
| `--network private\|host` | Override the profile network mode. The default is private. |

Private networking gives each launch its own loopback and ports. Host loopback
services and inbound ports are not forwarded. DNS requests use the host's
resolver, including a resolver on host loopback. Outbound destinations are not
restricted. Explicitly mounted Unix sockets still reach their host services.
Setup failures stop the launch; there is no automatic host-network fallback.

Private outbound networking uses `pasta` and requires `/dev/net/tun`.
To change an agent's default:

```nix
programs.aldur.codex.sandbox.network = "host";
programs.aldur.claude-code.sandbox.network = "host";
programs.pi.sandbox.network = "host";
```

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
project B. Network namespaces isolate loopback and ports, but do not restrict
outbound destinations.

The agent state is shared with the host. A sandboxed agent can change the
hooks, MCP servers and instructions that the host runs later. The sandbox
protects against mistakes and against access to the rest of the host, not
against an agent that targets its own configuration.

The sandbox trusts the kernel, `bubblewrap`, the launcher and the other host
processes. Each extra grant and `--git-write` makes the protection weaker.

## What the command sees

- **Filesystem.** The private root and home use tmpfs. Each launch uses
  separate directories on the host `/tmp` filesystem for `/tmp`, `/var/tmp`
  and `~/.cache`. The launcher removes them on exit or at the next launch
  after a forced stop.
- **Read-only.** The Nix profiles, `~/.local/bin`, some `/etc` files (users,
  hosts, DNS, TLS, Nix), and the Git, fish and direnv configuration.
  `/etc/passwd` and `/etc/group` are private copies that survive host rebuilds.
  Host account changes take effect on the next sandbox launch.
- **Writable.** The workspace, the `--rw` grants and the agent state. These
  are the real host directories. Changes stay after the sandbox exits.
- **Environment.** Only `PATH`, `EDITOR`, `VISUAL`, terminal, locale, TLS and
  `nix-ld` variables pass, plus the `--env` names and the profile allowlist.
  `TMUX_PANE` preserves tmux detection, including Codex's recovery from missed
  resize notifications. The `TMUX` socket address is excluded and the host
  tmux socket remains inaccessible.
  `HOME`, `TMPDIR`, `XDG_*`, `SHELL` and `GNUPGHOME` point into the sandbox.
  Bubblewrap itself starts with an empty environment, so its PID-1 supervisor
  does not expose inherited host variables through `/proc/1/environ`.
- **Services.** The Nix daemon socket, for builds (`allowNixDaemon`). A
  session bus proxy that reaches only the listed bus names
  (`extraDbusTalk`). Selected sockets from the runtime directory
  (`extraRuntimeDirAllowlist`).
  The Docker socket when enabled (`allowDocker` or `--docker`).
- **Isolation.** Own user, PID, IPC and UTS namespaces. No capabilities. A
  seccomp filter denies terminal input injection, foreground-terminal
  reassignment and operations on the inherited process group. The command
  keeps the controlling terminal, so it receives `SIGWINCH` on resize. Open
  files of the parent shell are closed. The sandbox stops when the launcher
  stops. Terminal output is not filtered.
- **Network.** Private by default, with outbound access through `pasta`.
  `--network host` shares the host network. The network supervisor stops
  the helper and its children when the launcher exits.

## Protected Git metadata

The agent must not add Git hooks or change Git configuration. The launcher
mounts `.git` read-only:

- at the root of each writable grant and in each nested repository,
- in worktrees and submodules, through the `gitdir:` pointer,
- through hard links, so a second name for the same file is protected too.

When one of these files does not exist, the launcher creates an empty
placeholder, so the agent cannot create it. The placeholder is removed when
the last sandbox that uses it exits.

`--git-write` disables this protection for one launch. `--rw .git` does not.

The shared Lazygit package ignores automatically discovered repository and
parent-directory configuration (`.lazygit.yml` and `.git/lazygit.yml`). User
configuration and explicitly selected config files still load and hot-reload.
This applies to terminal and LazyVim launches, without patching LazyVim.
The sandbox therefore treats `.lazygit.yml` as an ordinary project file and
never creates a placeholder for it. Unpatched Lazygit binaries do not have
this protection. See [the patch](../../../overlays/overrides/lazygit-user-config-only.patch).

The agent can edit all other files, including `CLAUDE.md`, `AGENTS.md`,
`.mcp.json` and the `.claude` or `.codex` directory of the project. Review
these changes before you use them on the host.

## Agent state

Home Manager registers a profile for each enabled agent. On Linux,
`nix run .#agent-sandbox` provides all three profiles. Each profile shares
sessions, settings and credentials with the host. Use the profile to grant
write access to agent state. The workspace and `--rw` cannot grant this access.

- `codex` mounts `~/.codex`.
- `claude` mounts `~/.claude` and `~/.claude.json`.
- `pi` mounts `PI_CODING_AGENT_DIR` or `~/.pi/agent` and passes the
  [Pi environment variables](../../../packages/pi/README.md#environment-variables).
  Relative paths start at the launch directory, even with `--workspace`.

`~/.claude.json` is a file mount. A rename over a mount point fails with
`EBUSY`; Claude Code 2.1 writes the file in place, so `claude mcp add` and
the startup writes reach the host. When the file is missing, the launcher
creates it before the first launch.

## Direnv

Direnv approvals and caches live in the sandbox home. The launcher refuses
to mount the host direnv state writable, also through a `/persist` path.
See the [direnv policy](../../shared/programs/direnv/README.md).

## Configuration

Set `filesystem.readOnlyPaths` and `filesystem.readWritePaths` under
`programs.aldur.codex.sandbox`, `programs.aldur.claude-code.sandbox` or
`programs.pi.sandbox`. Use strings to keep file contents out of the Nix store.
The other options are `network`, `allowNixDaemon`, `allowDocker`,
`allowJournal`, `extraEnvironmentAllowlist`, `extraRuntimeDirAllowlist` and
`extraDbusTalk`.
See [options.nix](options.nix).

Code: mount defaults in [package.nix](package.nix), argument parsing and the
`bwrap` command line in [agent-sandbox.sh](agent-sandbox.sh), agent state
and Git metadata protection in [launch.py](launch.py).

## Tests

`agent-sandbox-network` runs in a disposable VM, with software emulation when
KVM is unavailable. It checks a host-loopback DNS resolver, outbound HTTP to
a separate network, port isolation, an allowed Unix activity socket, exit
status, and cleanup after normal exit, TERM and KILL. It uses no public
endpoint. This does not verify host-specific Bee hook configuration.

`pi-model-relay` checks concurrent private relays, large responses, stdin,
exit status and cleanup without TUN or external network access.

```sh
nix build --no-link -L .#checks.x86_64-linux.agent-sandbox
```

This check runs in CI on Linux (replace `x86_64-linux` with
`aarch64-linux` on ARM). It uses a disposable synthetic host.

- `agent-sandbox` covers mounts, environment, open files, seccomp, the bus
  proxy, journal access, Git metadata protection, shared agent state and
  direnv, with and without `/persist`.
