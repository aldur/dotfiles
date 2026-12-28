# Run Codex, Claude or Pi

From the project directory on Linux, run `codex-yolo`, `claude-yolo` or
`pi-yolo`. Each launcher includes the client and selects its sandbox profile.
From another project, use `nix run "$HOME/dotfiles#codex-yolo"`.
The Git checkout excludes ignored build files. A `path:` URL includes them.

Put [sandbox options](agent-sandbox/README.md) first. Use `--` before
client options that the launcher also accepts. For example, `codex-yolo --help`
shows launcher help and `codex-yolo -- --help` shows Codex help.

```sh
codex-yolo --ro ~/dotfiles
claude-yolo --workspace ~/Work/project -- --resume
pi-yolo --hide .env
```

The agent can change files in the workspace without approval.
`--no-sandbox` runs directly on the host. Shell aliases block accidental
direct launches of enabled clients. Scripts can still call the binaries.

| Task | Command |
| --- | --- |
| Check the sandbox login | `codex-yolo login status` or `claude-yolo auth status` |
| Refresh Claude's model list for this session | `claude-yolo --refresh` |
| Check [Pi browser](../../packages/pi/README.md#browser) access | `pi-yolo mcp list` |
| Use Claude from Codex | `codex-yolo --profile codex --profile claude` |

With both profiles, every process in the sandbox can use both logins and
read both agents' [workspace sessions](agent-sandbox/README.md#agent-state).

## Update a client

Run `codex-yolo update`, `claude-yolo update` or `pi-yolo update`.
Updates use the release services and, for Pi, the npm registry.
The next sandbox launch uses the newer of the downloaded and system versions.
To revert to the system version, remove the corresponding link
(`codex`, `claude` or `pi`) from `~/.local/state/nix/agent-clients/`.

See [sandbox checks](agent-sandbox/README.md#tests) to test a client update.
