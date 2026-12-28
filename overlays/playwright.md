# playwright-lazy

[Pi](../packages/pi/README.md#browser) and
[Claude](../modules/home/claude/default.nix) use the same `pkgs.playwright-lazy`
package from [slim.nix](slim.nix), registered as `playwright-lazy` in both
clients. It provides Playwright MCP with Chromium installed on first use.
The [flake lock](../flake.lock) pins the MCP
server and browser. On Linux, [playwright-browser.nix](playwright-browser.nix)
keeps the Chromium headless shell and trims its runtime dependencies.

## First use

[playwright-lazy.nix](playwright-lazy.nix) installs the browser on first use.
Starting MCP and discovering tools do not install it. The first browser launch
builds the pinned Nix recipe and can take several minutes. Network access is
needed unless the required inputs are available. A failed installation can be
retried.

Concurrent workers share one installation. Both clients request isolated
browser contexts without personal cookies or profiles.

In the Linux agent sandbox, Syd protects the agent. Chromium runs in a
separate Bubblewrap sandbox with its own process namespace and browser
sandbox. It uses the same network policy. A private socket carries the
browser protocol. Playwright and Chromium share a temporary download
directory. Chromium has no mount for the workspace or agent credentials.
Playwright saves the results in the workspace.

## Cache warmup

The MCP package includes `playwright-browser-prefetch`. It installs the browser
without opening a page. Run it before an offline session and use the state
directory for the intended client:

| Client | State directory |
| --- | --- |
| Pi | `$PI_CODING_AGENT_DIR/browser`, or `~/.pi/agent/browser` |
| Claude | `$CLAUDE_CONFIG_DIR/browser`, or `~/.claude/browser` |
| Direct MCP use | `$XDG_CACHE_HOME/playwright-nix`, or `~/.cache/playwright-nix` |

Set `PLAYWRIGHT_BROWSER_STATE_DIR` when running the generic prefetch command
to select a client directory. Pi provides [dedicated commands](../packages/pi/README.md#browser)
that select its directory automatically.

On the host, each pin has a Nix garbage-collection root in its state
directory. Remove obsolete entries to permit garbage collection.

The agent sandbox uses the pinned browser from the Nix store when
available. It creates a new link in each session. It can also restore
a private build from the agent's Nix cache until garbage collection
removes it. Private-store containers must include the browser closure
in their store seed.
