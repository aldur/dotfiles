# Pi

## Run

On Linux, `nix run .#pi-yolo` starts Pi in the
[sandbox](../../modules/home/agent-sandbox/README.md#agent-state) with
read-only settings. By default, Pi does not see credentials from other
providers. Specify a provider with `--auth-provider <name>` (repeatable;
aliases: `gemini`, `claude`, `codex`, `copilot`, `bedrock`, `none`, `all`) or
with `--model <provider>/<id>`, `--provider <name>`, or `--models <provider>/*`.
When credentials exist and no provider is specified, an interactive session
prompts you to select one; non-interactive runs exit with an error.
`pi-yolo auth ...` keeps full `auth.json` access for sign-in and sign-out.
Use `pi-yolo update` to
[update the sandbox client](../../modules/home/agent-launcher/README.md#update-a-client).

To reach a local model server, share the host network for one session.
This removes network isolation.

```sh
nix run .#pi-yolo -- --network host
```

## Authentication

Pi stores credentials in `~/.pi/agent/auth.json`. Use `pi-yolo auth` to sign in,
sign out, or check provider readiness:

```sh
pi-yolo auth login <provider> [--api-key] [--no-browser]
pi-yolo auth logout <provider>
pi-yolo auth check --provider <provider>
```

`pi-yolo auth ...` gives full read and write access to `~/.pi/agent/auth.json`,
so changes save immediately. In sandboxed network mode, localhost OAuth
callbacks from a host browser cannot reach Pi; use `--no-browser` (device code
or pasted callback URL) or pass `--network host`.

In normal sessions, `pi-yolo` scopes `auth.json` to the selected provider(s)
and merges only those keys back on exit. If you run `/login` inside the TUI,
launch with `--auth-provider <provider>` or `--auth-provider all`; otherwise,
credentials for an unselected provider are discarded on exit.

## Standalone Pi

`nix run .#pi` uses the pinned version unless a self-managed
installation exists. Use `pi update` to update that installation.
On macOS, `pi-yolo` also runs on the host. See the
[container guide](../../base_hosts/pi-container/README.md) for Apple container.

The standalone wrapper updates `~/.pi/agent` by default.

- It merges the settings, keybindings, and MCP servers from [home.nix](home.nix)
  into `settings.json`, `keybindings.json`, and `mcp.json`. Declared keys replace
  existing values, including the extensions list. Other keys stay in place.
- It links `AGENTS.md` to the shared
  [agent instructions](../../modules/home/agents/AGENTS.md) and links the
  shared [skills](../../skills) under `skills/`.
- It moves an existing `AGENTS.md` or `skills/` directory to a
  `.dotfiles-backup.*` directory before replacing it with a link. Existing
  settings and keybindings are merged in place, without such a backup.

Set `PI_CODING_AGENT_DIR` to use another directory. For Home Manager, add
extension paths through `programs.pi.settings.extensions`.

Use `packages.${system}.pi.override { selfUpdates = false; }` to run the pinned
version. Set `plugins = { };` to remove bundled plugins, or extend `pi.plugins`.
Overrides retain the standalone launcher. Home Manager writes
`.pi/agent/.home-manager`; the launcher leaves its configuration to Home Manager.

The package definitions are in [overlay.nix](overlay.nix). The standalone
wrapper is in [standalone.nix](standalone.nix).

## Environment variables

| Variable | Purpose | Default |
| --- | --- | --- |
| `PI_CODING_AGENT_DIR` | Pi settings, skills, and session directory. | `~/.pi/agent` |
| `LLAMA_BASE_URL` | llama.cpp server URL. Pi removes a final `/v1`. | Unset; use `/login llama.cpp`. |
| `LLAMA_API_KEY` | llama.cpp API key. | `local` |
| `PI_OPENAI_BASE_URL` | OpenAI-compatible API URL, including `/v1`. | Unset; discovery is disabled. |
| `PI_OPENAI_API_KEY` | OpenAI-compatible API key. | `no-key` |
| `PI_OPENAI_PROFILE` | models.dev provider ID for model metadata (with `--full-model-catalog`). | Unset; use endpoint metadata. |
| `PI_SUBAGENT_CONCURRENCY` | Maximum concurrent subagent workers for each provider. | `4` |
| `PI_SUBAGENT_MAX_TASKS` | Maximum tasks in one parallel subagent call. | `8` |
| `PI_TELEMETRY` | Pi telemetry setting. | `0` |
| `PI_SKIP_VERSION_CHECK` | Skip Pi's startup version check. | `1` for normal runs. |
| `PNPM_HOME` | Self-managed Pi installation directory. | `${XDG_DATA_HOME:-~/.local/share}/pnpm` on Linux; `~/Library/pnpm` on macOS. |

The `pi` profile passes `PI_CODING_AGENT_DIR` and the listed `LLAMA_*`,
`PI_OPENAI_*` and `PI_SUBAGENT_*` variables to the sandbox.
See the [sandbox guide](../../modules/home/agent-sandbox/README.md)
for environment handling.

## Settings and skills

The defaults in [home.nix](home.nix) use Pi's regular terminal mode and show
startup messages. Up and Ctrl+P move up; Down and Ctrl+N move down in the
editor and menus. In the session picker, Ctrl+Alt+P toggles paths and
Ctrl+Alt+N toggles the named-session filter. In the scoped model picker,
Ctrl+Alt+P toggles the provider. The forward model-cycle shortcut is disabled.
The [wrapper](pi.nix) disables Pi telemetry and its automatic version check by
default.

Pi uses the shared [skills](../../skills) and
[agent instructions](../../modules/home/agents/AGENTS.md).

## Web search

[pi-web-access](https://pi.dev/packages/pi-web-access) provides `web_search`
and `fetch_content`. Search works without an API key. The
[Nix package](overlay.nix) adds two providers to automatic
search. If Exa and other available providers fail or return no results, Pi
can send the same query to Keenable and then DuckDuckGo. Set
`TAVILY_API_KEY` to include Tavily.

The [pin updater](../update-pins/README.md) updates `pi-web-access` and tests
the search fallback. `pi update` updates Pi itself.

## Browser

Run `pi-yolo mcp list` to check that `playwright-lazy` connects.
Before an offline session, run `pi-yolo browser-prefetch`.
For standalone Pi, use `pi` in place of `pi-yolo`.

Each worker saves downloads, snapshots and screenshots in
`.pi-browser/worker-*/` under its working directory. Tool results include
the paths. Files remain after exit.

Include `codemode` in explicit tool lists. Find browser tools with
`searchTools()` or `describeNamespace("mcp__playwright_lazy")`.

[Browser settings](browser.nix) enable Chromium's sandbox. See the
[shared browser guide](../../overlays/playwright.md#cache-warmup) for cache
locations and cleanup. To omit the browser and its installer, set
`playwright-lazy = null` in the Pi package override. Container images
use this override.

## Models

The [project models extension](plugins/pi-project-models/index.ts) reads
`./.pi/models.json` in a trusted project. Pi also reads its usual agent
`models.json`. Use a separate provider ID for each endpoint. A project
provider replaces the model list for the same ID.

Use JSON with a `providers` object and a `models` list for each provider.
The extension supports chat models. Keep `modelOverrides` and `oauth` in
the agent file.

Edit the project file on the host. The sandbox mounts `./.pi` read-only.
Pi can run commands and send credentials to endpoints in this file.
Sandboxed `pi-yolo` passes `--approve` for the current run. Use
`pi-yolo -- --no-approve` to skip project files. On the host, use
`pi --approve --list-models` to include models from a trusted project.

Pi's built-in [llama.cpp provider](https://docs.pi.dev/latest/llama-cpp)
discovers models on a llama.cpp router. Set `LLAMA_BASE_URL` or run
`/login llama.cpp` to enable it. Use `/llama` to load and unload models.
`--no-extensions` also disables it; add `-e builtin:llama.cpp` to keep it.

Only interactive and RPC sessions get the model list from the server. Print
mode (`-p`) uses the list that the last of those sessions stored, so with a
new agent directory it finds no llama.cpp models.

The built-in provider offers only the `off` and `medium` thinking levels. When
a loaded model's chat template accepts the Qwen `reasoning_effort` values
`low`, `medium`, and `xhigh`, [pi-llama-effort](plugins/pi-llama-effort/index.ts)
also offers `low` and `max`. Pi's `max` sends `xhigh`. The extension reads
the template from `/props` when you select the model. If the request fails,
Pi shows a warning and keeps the built-in levels. Pi sets the startup level
before the extension reads the template, so `--thinking low` and `--thinking max` start
at `medium`. Select the level again after startup.

The [OpenAI-compatible extension](plugins/pi-openai-discovery/index.ts)
discovers models from `/v1/models`. For example:

```sh
export PI_OPENAI_BASE_URL=http://localhost:8080/v1
export PI_OPENAI_API_KEY=your-api-key
pi
```

Set `PI_OPENAI_API_KEY` if the server requires a key. By default, the extension
does not load the full models.dev catalog and uses metadata from the endpoint.
Pass `--full-model-catalog` and set `PI_OPENAI_PROFILE` to a models.dev provider
ID to supply catalog metadata for matching model IDs. The extension warns and
uses an 8,192-token context when no context length is available. Open `/model`
to refresh the list. A failed refresh keeps the last list for that session.

The full models.dev catalog is built from a pinned upstream revision in
[models-catalog](models-catalog/default.nix). The catalog and its generator
use the upstream dependency lock. The [update workflow](../../.github/workflows/update-pinned-packages.yml)
checks the catalog pin.
Model filenames use hexadecimal IDs during the build to prevent case
collisions on macOS. The generator restores the original IDs. Build checks
cover case differences and model aliases.

## Extensions

- [pi-daybreak](plugins/pi-daybreak): adds `/daybreak` for `openai` through the
  Responses API (ChatGPT sign-in or API key) and for `openai-codex` login.
  Open the menu, or use `blue`, `red`, `on`, `off`, `toggle`, `default`, or `status`.
  `on` restores the last tier (initially Blue). `off` sends `standard`;
  `default` leaves the request unchanged. Each session start, resume, or reload
  resets to `default`. The footer shows the requested setting and the program
  reported by the last response, if available. A warning shows if they differ.
  `status` also shows the last request prepared by the plugin and the program
  reported by the response, if available.
  Select a compatible model with `/model`. Red requires a Red-compatible model;
  GPT-6 Sol uses Blue, even for accounts with Red approval. See the
  [OpenAI Daybreak guide](https://developers.openai.com/api/docs/guides/daybreak).
- [pi-keep-model](plugins/pi-keep-model) saves the last interactive model selection
  for each provider in `~/.pi/agent/.sandbox-models/`. All workspaces that use
  the same Pi agent directory share these preferences. Explicit `--model` and `--models` options
  and existing sessions take precedence. `/new` keeps the active provider,
  model, and thinking level.
- [pi-llama-effort](plugins/pi-llama-effort): Qwen reasoning effort levels for llama.cpp models.
- [pi-openai-discovery](plugins/pi-openai-discovery): OpenAI-compatible model discovery.
- [pi-no-docs](plugins/pi-no-docs): removes the Pi documentation section from the default prompt.
- [pi-notify](plugins/pi-notify) sends a terminal notification when Pi finishes work
  in regular mode while the terminal is out of focus. In tmux, it rings the bell.
- [pi-startup-header](plugins/pi-startup-header): hides the default startup header.
- [pi-statusline](plugins/pi-statusline): displays session status in the footer.
- [pi-throughput](plugins/pi-throughput): displays response and prompt processing rates.
- [pi-subagents](https://pi.dev/packages/pi-subagents): subagent delegation
  with built-in agents (`scout`, `worker`, `reviewer`, `researcher`, `oracle`,
  `delegate`), background runs, resume, steering, and scripted workflows.
  Bundled from upstream in [overlay.nix](overlay.nix).
- [pi-system-prompt](plugins/pi-system-prompt): adds a read-only `/system-prompt` command.
- [pi-prompt-stash](plugins/pi-prompt-stash): Alt+S stores or restores the prompt.
  If both contain text, it swaps them.

All Pi tests are in [tests](tests). The package checks its extensions during
the Nix build. The
[standalone test](tests/standalone.nix) checks the managed settings and file links.
The [extension test](tests/extensions/default.nix) checks revision changes,
individual extension paths, and subagent startup without model requests.

```sh
nix build .#pi .#checks.x86_64-linux.pi-standalone .#checks.x86_64-linux.pi-extensions
```
