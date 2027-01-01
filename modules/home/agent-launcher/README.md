# Run Antigravity, Codex, Claude or Pi

From the project directory on Linux, run `agy-yolo`, `codex-yolo`, `claude-yolo` or
`pi-yolo`. Each launcher includes the client and selects its sandbox profile.
From another project, use `nix run "$HOME/dotfiles#codex-yolo"`.
The Git checkout excludes ignored build files. A `path:` URL includes them.

Put [sandbox options](../agent-sandbox/README.md) first. Use `--` before
client options that the launcher also accepts. For example, `codex-yolo --help`
shows launcher help and `codex-yolo -- --help` shows Codex help.
Use `pi-yolo -- update` to send `update` to Pi.

For Google Antigravity CLI, set `programs.aldur.antigravity.enable = true;`
in Home Manager or run `nix run "$HOME/dotfiles#agy-yolo"`.
Use `agy-yolo login --no-browser` to sign in. Only sandbox launches add
`--dangerously-skip-permissions`.
The sandbox skips the setup wizard and trusts the selected workspace
for that launch. For a personal account, open `/config`
and set **Enable Telemetry** to **Off**. [Antigravity](https://antigravity.google/docs/settings/)
saves this choice with the account.

Sandboxed Codex requires `--no-daemon` support. The launcher supplies
workspace trust for the current process. It does not save that trust
in a profile or in `config.toml`.

The Codex launcher skips workspace trust for management commands.
For a new interactive session, the sandbox selects the read-only
`sandbox` profile unless you specify a profile. This keeps the default
effort for the current model. In `/model`, press `s` to change only the
current session.
Use `codex-yolo --no-sandbox -- -p NAME` to select a host profile.
Sandbox sessions cannot read host profiles.

Claude stores workspace trust in a private file for each sandbox launch.
A host session can save trust in `~/.claude.json`. Commands such as
`auth status` and `mcp list` skip the launcher’s trust and model updates.

Codex and Claude wait up to 30 seconds for another login check to finish.
The login check then has its own 30-second limit.

```sh
codex-yolo --ro ~/dotfiles
claude-yolo --workspace ~/Work/project -- --resume
pi-yolo --hide .env
```

In the sandbox, Codex can run project hooks, Claude can start project MCP
servers, and Pi can load project extensions without a prompt. These processes
can access the selected profiles' credentials and use the permitted network.
Use `pi-yolo -- --no-approve` to skip Pi project files.

The agent can change files in the workspace without approval.
`--no-sandbox` runs directly on the host. Shell aliases block accidental
direct launches of enabled clients. Scripts can still call the binaries.

| Task | Command |
| --- | --- |
| Check the sandbox login | `codex-yolo login status`, `claude-yolo auth status`, or `pi-yolo auth check --provider <name>` |
| Refresh Claude's model list for this session | `claude-yolo --refresh` |
| Check [Pi browser](../../../packages/pi/README.md#browser) access | `pi-yolo mcp list` |
| Use Claude from Codex | `codex-yolo --profile codex --profile claude` |

With both profiles, every process in the sandbox can use both logins and
read both agents' [workspace sessions](../agent-sandbox/README.md#agent-state).

## Update a client

Run `agy-yolo update`, `codex-yolo update`, `claude-yolo update` or `pi-yolo update`.
The update runs on the host. Do not pass sandbox options to `update`.
Updates use the release services and, for Pi, the npm registry.
The next sandbox launch uses the newer of the downloaded and system versions.
To revert to the system version, remove the corresponding link
(`agy`, `codex`, `claude` or `pi`) from `~/.local/state/nix/agent-clients/`.

See [sandbox checks](../agent-sandbox/README.md#tests) to test a client update.

## Launcher files

[default.nix](default.nix) builds each command from the
[shared options](../agent-sandbox/options.nix). [launch.sh](launch.sh)
sends the leading options to the launcher, sandbox or client session.
[client.sh](client.sh) selects the executable and runs explicit updates.
[release.nix](release.nix) reads release data only for an update.

The [Codex](../codex/session.py) and [Claude](../claude/session.py)
sessions use [login.py](login.py) to serialize login checks and handle
terminal signals. [Pi](../../../packages/pi/yolo.nix) starts its
[launcher](../../../packages/pi/launcher.sh) directly.
