# Agent sandbox

On Linux, use the [agent launchers](../agent-launcher/README.md) for Antigravity,
Codex, Claude or Pi. To run a shell without agent credentials, start in the project
directory and run `agent-sandbox -- bash`.

**Workspace changes persist on the host.** Review scripts, instructions
and hooks before you run them outside the sandbox.

```sh
agent-sandbox --workspace ~/Work/project --ro ~/Documents/reference -- bash
agent-sandbox --profile codex -- codex
```

## Files and environment

| Option | Access |
| --- | --- |
| `--workspace DIR` | Read and write the project. Defaults to the current directory. |
| `--ro PATH` | Read an extra path or protect a path inside the workspace. |
| `--rw PATH` | Read and write an extra path on the host. |
| `--hide PATH` | Show an existing file or directory as empty. |
| `--env NAME` | Pass an extra environment variable to the command. |
| `--profile NAME` | Mount [agent state](#agent-state) for `agy`, `codex`, `claude` or `pi`. |

Paths must exist. The launcher checks symlink targets and rejects broad
grants such as your home directory or `/tmp`. Repeat options for additional
paths, variables or profiles. Read-only mounts take precedence.

Each launch has a private home, cache and temporary directories. The
command can read Nix profiles, selected system files and the direnv files
in [package.nix](package.nix). [Direnv approvals](../../shared/programs/direnv/README.md)
stay separate from the host. Git uses the [shared settings](../../shared/programs/git.nix).
The launcher omits personal Git and fish settings and `~/.local/bin`.
Use `--ro ~/.local/bin/tool` to share one tool.

The launcher starts a filtered session bus proxy only when a selected
profile lists services in `extraDbusTalk`. See [agent-sandbox.sh](agent-sandbox.sh)
for the environment and socket lists. Terminal output is unfiltered.

## Git and project settings

Git metadata and project settings (`.mcp.json`, `.agents`, `.claude`,
`.codex` and `.pi`) are protected. The launcher reserves missing names
at writable roots until the last session exits. Agents can edit project
instructions by default. Use `--ro AGENTS.md` or `--ro CLAUDE.md` to protect them.

- With Syd, nested repositories and submodules are read-only by default.
  The agent can read secrets, instructions and FIFOs. Syd blocks connections
  to Unix sockets and writes to FIFOs in these directories. Use `--hide DIR`
  to hide a repository or `--rw DIR` to edit its files.
- With `--no-syd`, nested repositories and submodules appear empty unless
  you grant access with `--ro DIR` or `--rw DIR`. For linked worktrees,
  add `--ro /path/to/repo/.git` to read the common Git directory.
- Use `--no-syd` only for trusted tools that must change the filesystem
  root. This permits new nested repositories and settings. Existing
  project instructions become read-only. Nix builds need no exception.
- `--no-syd --git-write` also permits changes to existing Git hooks and
  configuration. Only the [patched Lazygit](../../../overlays/overrides/lazygit-user-config-only.patch)
  ignores automatically discovered repository configuration.

## Network

| `--network` | Access |
| --- | --- |
| `internet` (default) | Public destinations and DNS. |
| `private` | TCP port 443 on the [configured hosts](package.nix). |
| `host` | The host network, including local services. No network isolation. |

The first two modes isolate loopback and block private addresses by
default. Both require TUN, pasta and nftables. With multiple profiles,
the launcher combines host lists and uses the most restrictive mode
unless you specify `--network`.

Use `--allow-host NAME` to permit TCP port 443 for one session, including
private addresses. The launcher resolves names once. Other sites on the
same addresses share access. Network rules do not restrict Unix sockets.

## Devices and services

These grants are off by default. Host permissions still apply.

| Option | Access |
| --- | --- |
| `--kvm` | `/dev/kvm` for the agent and its Nix builds. |
| `--tun` | `/dev/net/tun` for nested networks. |
| `--vsock` | `/dev/vhost-vsock`. Guests can reach host services even in private mode. |
| `--gpu` | `/dev/dri/renderD128`, its sysfs directory and Vulkan manifests. |
| `--journal` | Read host system and user logs with `journalctl`. |
| `--docker` | Use the current user's local rootless Docker daemon. |

**Docker can access host files outside the workspace** with your permissions.
Unset `DOCKER_CONTEXT`. Select a local Unix socket with `DOCKER_HOST` or use
the default `$XDG_RUNTIME_DIR/docker.sock`. The launcher rejects rootful
daemons and does not copy registry credentials.

## Agent state

Every process can read and change the credentials and sessions of all
selected profiles. Nix supplies read-only settings, instructions and skills.

**Login.** Sign in with the launcher. Each agent shares one login across
workspaces. For a read-only agent directory, the launcher stores credentials
in `.sandbox-auth/`. Profiles with `scopedAuth` expose
only the top-level JSON keys listed in `AGENT_SANDBOX_AUTH_KEYS` (or `*` for
all keys) and merge only those keys back on exit.

Project commands can change or delete the host login. Antigravity uses
private copies of the host tokens and the empty `-unified-session` marker.
On exit, the launcher saves changes only if the host login has not changed
since launch. Close other sessions before switching accounts.

For other clients, the launcher links the host credential file to a file in
`.sandbox-login/`. Writes to the shared file take effect immediately. If a
client replaces or deletes the link, the launcher applies that change when
the client exits.

Codex and Claude serialize login checks. After acquiring the lock, a
check has up to 30 seconds, including retries. Closing the terminal or
pressing Ctrl-C during startup lets the check finish. A forced stop or
token rotation can require a new sign-in.

**History.** Each client sees only the sessions for the resolved workspace
path. To find a missing session, check `--workspace` first.

| Agent | Host directories |
| --- | --- |
| Antigravity | `conversations` and `brain` under `~/.gemini/antigravity-cli` |
| Codex | `~/.codex/sessions` and `~/.codex/archived_sessions` |
| Claude | `~/.claude/sessions` and `~/.claude/projects` |
| Pi | `sessions` under `PI_CODING_AGENT_DIR` or `~/.pi/agent` |

Pi workspaces share read and write access to `.sandbox-models/` in the Pi
agent directory. A model selection for a provider applies to all workspaces.

Antigravity also needs the project record to resume a conversation. The
sandbox mounts `.sandbox-state/<workspace-key>/projects` from the login
directory at `~/.gemini/config/projects`. It restores the default project
if the record is missing.

To import older transcripts, stop writers and preview the copy from the
dotfiles checkout. Add `--apply` after you check the paths. The script
keeps originals and skips existing files.

```sh
python3 -I modules/home/agent-sandbox/migrate-history.py
```

## Nix build reuse

Use `nix build --no-link` to avoid stale links. With a store database,
the sandbox starts a private daemon on demand. Without one, the store
is read-only. The host daemon socket stays hidden.

All workspaces for one user can read sources and outputs in
`~/.cache/nix/agent-sandbox`. When free space falls below 64 GiB, the
private daemon collects unused paths to restore 128 GiB of free space
if possible. Temporary overlays are removed in the background after exit.

## Configuration

Set [profile options](options.nix) under `programs.aldur.codex.sandbox`,
`programs.aldur.claude-code.sandbox` or `programs.pi.sandbox`.
Use strings for filesystem paths to keep files out of the Nix store.
In private mode, `allowedHosts` replaces the default list. Use `[]` to block
outbound connections.

```nix
programs.aldur.codex.sandbox = {
  network = "private";
  allowedHosts = [ "api.openai.com" "chatgpt.com" "auth.openai.com" ];
};
```

## Startup time

Run this command on the host from the dotfiles checkout after you activate the build:

```sh
python3 -I modules/home/agent-sandbox/benchmark.py
```

The benchmark builds the selected launchers and sandbox from this checkout.
It prints their store paths before timing starts. No activation is necessary.
By default, it measures `--version` for all four launchers and reports medians
for seven warm runs. Use `--client codex`, `--client claude`, `--client agy`,
or `--client pi` to select one or more clients. The workspace policy, shell,
and Pi RPC probes overlap. Do not add their times.

To measure interactive startup, use a trusted workspace. Normal login checks
and startup hooks can run. The probe waits for the client to display pasted
text, clears it, and exits without submitting a prompt. If Antigravity shows
the login menu, the benchmark retries with a dummy Gemini key and a loopback
endpoint. The `agy-yolo Gemini fixture` result excludes Google sign-in.

Interactive shutdown starts at the last Ctrl-D. The probe exits immediately
after the input test. Background startup work can delay this exit.

```sh
python3 -I modules/home/agent-sandbox/benchmark.py --interactive --runs 3
```

The Pi probes use offline mode without saving a session. The RPC probe waits
for a `get_state` response. A final run shows Pi's internal startup timings.
Inside a Pi sandbox, only direct Pi measurements are available.

## Tests

Run the [offline checks](tests) from the dotfiles checkout. Replace
`x86_64-linux` with `aarch64-linux` on ARM.

```sh
nix build --no-link -L .#checks.x86_64-linux.{agent-sandbox,agent-sandbox-modules,agent-sandbox-transport,agent-yolo-cli,agent-yolo-lifecycle}
```

To test local client binaries against the [local provider](tests/transport.py),
run the following command. This does not test live accounts.

```sh
nix run .#checks.x86_64-linux.agent-sandbox-transport.runner -- \
  --codex ~/.local/bin/codex --claude ~/.local/bin/claude
```
