# `-yolo` launchers

`codex-yolo`, `claude-yolo` and `pi-yolo` use
[`agent-sandbox`](agent-sandbox/README.md) with the matching `--profile`.
On Linux, use `nix run .#codex-yolo`, `nix run .#claude-yolo` or
`nix run .#pi-yolo`. Each launcher includes its client.
Outside the sandbox, Codex and Claude prefer an installed client on `PATH`.
See the [Pi guide](../../packages/pi/README.md) for the `pi-yolo` environment.

```sh
codex-yolo --ro ~/dotfiles --workspace .
claude-yolo --ro ~/dotfiles --workspace . -- --resume
codex-yolo --kvm
claude-yolo --kvm
codex-yolo --tun
codex-yolo --vsock --gpu
codex-yolo --docker
claude-yolo --docker
codex-yolo --journal
pi-yolo --ro ~/dotfiles --hide .env
```

The `*-yolo` launchers accept the same sandbox options before the agent
arguments, with the matching agent profile selected by default. Use `--`
to end wrapper options explicitly; otherwise the first unrecognized argument
starts the agent arguments. Sandbox options cannot be used with `--no-sandbox`
or when the agent sandbox is disabled.

For a shared review, run `codex-yolo --profile codex --profile claude`.
Codex can then run `claude -p` in the same sandbox. All processes in this
session can use both logins and read both agents’ sessions for this workspace.

Interactive shells block `claude`, `codex`, and `pi` when the matching agent
is enabled. Use its `-yolo` command instead. The guard is a shell alias; it
does not block scripts or direct executable paths. Containers retain their
existing commands.

## Client updates

On Linux, use `codex-yolo update`, `claude-yolo update`, or `pi-yolo update`.
Nix checks the Codex and Claude downloads against the release metadata.
For Pi, Nix checks the release lockfile, installs the npm
packages, and applies the same login change as the system package.
For missing integrity hashes, Nix uses the npm registry. These updates
require trust in the release services and, for Pi, the npm registry.
The next session uses the newer of the downloaded and system versions.
Shared profiles also select newer downloads for review commands.
No system switch is necessary.
To use the system package again, remove the link for the client under
`~/.local/state/nix/agent-clients/` (`codex`, `claude`, or `pi`).

## Claude state

Use `claude-yolo --refresh` to update the model list for one sandbox
session. The client uses the same temporary `~/.claude.json` for the
refresh and workspace trust. Neither change persists on the host.
Outside the sandbox, the launcher refreshes the list after an upgrade
or after seven days. A failed refresh keeps the previous timestamp.

[Checked writes](claude/claude-state.py) preserve bind-mounted inodes.
They reject links and unsafe permissions. They are not crash-atomic.

## Tests

```sh
nix build --no-link -L \
  .#checks.x86_64-linux.agent-sandbox-transport \
  .#checks.x86_64-linux.agent-sandbox-modules \
  .#checks.x86_64-linux.agent-yolo-cli
```

These checks run in CI on Linux (replace `x86_64-linux` with
`aarch64-linux` on ARM). Each uses a disposable synthetic host.

- `agent-sandbox-transport` checks that Codex, Claude and Pi send the
  previous prompt and reply after a restart. Pi also loads a local extension.
  A local server returns fixed Responses and Messages event streams.
  The Codex and Claude TLS checks cover plain CA files and NixOS
  `/etc/static` symlinks, check a control outside the agent
  sandbox, and require rejection of an untrusted CA and a wrong hostname.
  Certificate failures must produce a TLS rejection alert (Codex) or an explicit
  certificate error (Claude), with no HTTP request reaching the server. A timeout
  cannot pass the test. It uses a generated CA, a temporary home and a private
  network namespace, so it needs no account or public network access.
- `agent-sandbox-modules` evaluates the agent enable/disable combinations
  and executes the generated `codex-yolo` and `claude-yolo` scripts against
  a recording client. It checks argument boundaries, editor variables,
  exit status, actual sandbox selection, `--no-sandbox`, Claude trust and
  refresh modes, and both Codex standalone installation layouts.
  It also checks the Pi profile, session access and environment isolation.
- `agent-yolo-cli` runs the flake-pinned Codex and Claude clients through
  those same generated launchers in real PTYs. It types a draft, opens an
  external editor with Ctrl-G, verifies the draft reaches the editor and
  the edited text returns to the composer, then exits and checks terminal
  restoration. It covers `EDITOR` fallback and `VISUAL` precedence.

`pi-completions` checks the fish completions of `pi-yolo` for the wrapper
options and the Pi arguments. It does not launch `pi-yolo`.

The wrapper and CLI checks use [yolo-e2e.py](agent-sandbox/tests/yolo-e2e.py), dummy
configuration and credentials, a cleared host environment and a network
namespace with no external access. They make no model calls. PTY failures
include the rendered terminal screen and every interaction has a deadline.
These checks cover local launch and editing behavior; authenticated model
responses and remote services need separate online testing.

After updating the standalone clients, run the transport check against them:

```sh
nix build .#checks.x86_64-linux.agent-sandbox-transport.runner -o /tmp/agent-transport-runner
/tmp/agent-transport-runner/bin/agent-sandbox-transport-test \
  --codex ~/.local/bin/codex --claude ~/.local/bin/claude
```

Use `--agent codex` or `--agent claude` to select one client. Omitted binary
overrides use the flake-pinned installation.

The transport fixture tests HTTPS Responses and Messages requests. It does
not certify live account authentication, WebSocket transport, or third-party
MCP services.
