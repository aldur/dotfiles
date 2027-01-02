{
  pkgs,
  pi,
  pi-yolo,
}:
let
  inherit (pkgs) lib;
  probe = pkgs.writeTextDir "index.ts" ''
    import * as fs from "node:fs";
    export default function(pi) {
      pi.on("session_start", () => {
        fs.writeFileSync(process.env.PI_TEST_LOG, JSON.stringify({
          extensions: JSON.parse(process.env.DOTFILES_PI_EXTENSIONS),
          tools: pi.getAllTools().map(tool => tool.name),
          commands: pi.getCommands().map(command => command.name),
        }));
        process.exit(0);
      });
    }
  '';
  searchProbe = pkgs.writeTextDir "index.ts" ''
    import web from "${pi.plugins.pi-web-access.entryPoint}";
    export default async function(pi) {
      let search;
      await web({
        ...pi,
        registerTool(tool) {
          if (tool.name === "web_search") search = tool;
          pi.registerTool(tool);
        },
      });
      pi.on("session_start", async (_, ctx) => {
        const hosts = [];
        globalThis.fetch = async (url) => {
          const host = new URL(url).hostname;
          hosts.push(host);
          if (host === "api.exa.ai") return Response.json({ results: [] });
          if (host === "api.keenable.ai") return new Response("Rate limit", { status: 429 });
          if (host !== "html.duckduckgo.com") throw Error(host);
          return new Response('<div class="result"><a class="result__a" href="https://example.org/">Fixture</a></div>');
        };
        const result = await search.execute("test", { query: "fixture" }, undefined, undefined, ctx);
        const query = result.structuredContent.queries[0];
        process.exit(hosts.join() === "api.exa.ai,api.keenable.ai,html.duckduckgo.com" &&
          query.results[0].url === "https://example.org/" ? 0 : 1);
      });
    }
  '';
  plugins = pi.plugins // { ci-repair-session = probe; };
  configured = pi.override {
    selfUpdates = false;
    inherit plugins;
  };
  sandboxPi = pi.override {
    selfUpdates = false;
    sandboxClient = true;
  };
  bare = configured.override { plugins = { }; };
  withoutBrowser = bare.override { playwright-lazy = null; };
  home = (lib.evalModules {
    specialArgs = { inherit pkgs; };
    modules = [
      ../home.nix
      {
        options.home = lib.mkOption { type = lib.types.lazyAttrsOf lib.types.anything; default = { }; };
        config.programs.pi = {
          enable = true;
          settings = { tuiMode = "minimal"; retry.enabled = false; };
          keybindings."tui.editor.cursorUp" = [ "ctrl+k" ];
        };
      }
    ];
  }).config;
  managed = pkgs.writeText "pi-test-managed.json" (
    builtins.toJSON { inherit (home.programs.pi) settings keybindings mcp; }
  );
in
pkgs.runCommand "pi-standalone-test" { } ''
  export HOME="$TMPDIR/home"
  export PI_CODING_AGENT_DIR="$HOME/agent"
  export PNPM_HOME="$HOME/pnpm"
  mkdir -p "$PI_CODING_AGENT_DIR/skills/writing-well"
  printf 'local instructions' > "$PI_CODING_AGENT_DIR/AGENTS.md"
  printf 'local skill' > "$PI_CODING_AGENT_DIR/skills/writing-well/SKILL.md"

  ln -s ${builtins.storeDir}/old-tavily-skills-1/tavily-search "$PI_CODING_AGENT_DIR/skills/tavily-search"
  ${pkgs.lib.getExe pi} --version
  ${pkgs.lib.getExe pi} browser-prefetch --help
  test ! -e "$PI_CODING_AGENT_DIR/browser"
  backup=("$PI_CODING_AGENT_DIR"/.dotfiles-backup.*)
  test "''${#backup[@]}" = 1
  test "$(cat "''${backup[0]}/AGENTS.md")" = 'local instructions'
  test "$(cat "''${backup[0]}/skills/writing-well/SKILL.md")" = 'local skill'
  cmp "$PI_CODING_AGENT_DIR/AGENTS.md" ${../../../modules/home/agents/AGENTS.md}
  cmp "$PI_CODING_AGENT_DIR/skills/writing-well/SKILL.md" ${../../../skills/writing-well/SKILL.md}
  test ! -L "$PI_CODING_AGENT_DIR/skills/tavily-search"

  ${pkgs.lib.getExe pi} --version
  backups=("$PI_CODING_AGENT_DIR"/.dotfiles-backup.*)
  test "''${#backups[@]}" = 1

  rm "$PI_CODING_AGENT_DIR/skills"
  ln -s /old/skills "$PI_CODING_AGENT_DIR/skills"
  ${pkgs.lib.getExe pi} --version
  cmp "$PI_CODING_AGENT_DIR/skills/writing-well/SKILL.md" ${../../../skills/writing-well/SKILL.md}
  backups=("$PI_CODING_AGENT_DIR"/.dotfiles-backup.*)
  test "''${#backups[@]}" = 2

  ${lib.getExe pkgs.python3} - "$PI_CODING_AGENT_DIR" <<'PY'
  import json, sys
  from pathlib import Path
  agent = Path(sys.argv[1])
  settings = json.loads((agent / "settings.json").read_text())
  assert settings["tuiMode"] == "regular"
  assert settings["subagents"]["defaultSubagentOnlyExtensions"] == [${builtins.toJSON pi.plugins.pi-web-access.entryPoint}], settings
  assert "ctrl+p" in json.loads((agent / "keybindings.json").read_text())["tui.editor.cursorUp"]
  browser = json.loads((agent / "mcp.json").read_text())["mcpServers"]["playwright-lazy"]
  assert Path(browser["command"]).is_file()
  assert browser["exposure"] == "codemode"
  PY

  mkdir -p "$PNPM_HOME/bin"
  cat > "$PNPM_HOME/bin/pi" <<'SH'
  #!${pkgs.runtimeShell}
  printf '%s\0' "$@" > "$HOME/pi-args"
  echo self-managed-fixture
  SH
  chmod +x "$PNPM_HOME/bin/pi"
  # A second Pi wrapper on PATH must not add the extensions again.
  test "$(${lib.getExe pi} --version)" = self-managed-fixture
  mv "$HOME/pi-args" "$HOME/expected-args"
  test "$(PATH="${pi}/bin:$PATH" ${lib.getExe pi-yolo} --no-sandbox --version)" = self-managed-fixture
  cmp "$HOME/expected-args" "$HOME/pi-args"
  export PI_CODING_AGENT_DIR="$HOME/override-agent"
  test "$(${lib.getExe configured} --version)" = '${pkgs.pi-coding-agent.version}'
  cmp "$PI_CODING_AGENT_DIR/AGENTS.md" ${../../../modules/home/agents/AGENTS.md}
  test -L "$PI_CODING_AGENT_DIR/skills/writing-well"
  test -f "$PI_CODING_AGENT_DIR/settings.json"
  test "$(${lib.getExe bare} --version)" = '${pkgs.pi-coding-agent.version}'

  # The first plugin load must reuse the cache from the package.
  (
    export PATH="${pkgs.pi-coding-agent}/bin:$PATH" XDG_CACHE_HOME="$TMPDIR/sandbox-cache"
    export TMPDIR="$TMPDIR/sandbox-tmp"
    mkdir -p "$TMPDIR"
    cache="$XDG_CACHE_HOME/pi/jiti"
    ${lib.getExe sandboxPi} --version >/dev/null
    nodeCache=("$TMPDIR"/node-compile-cache/v*-"$UID")
    test -w "''${nodeCache[0]}"
    test "$(find "''${nodeCache[0]}" -type f | wc -l)" -gt 1
    test -n "$(ls -A "$cache")"
    test -w "$cache"
    touch "$TMPDIR/before-load"
    ${lib.getExe sandboxPi} --offline --help -e ${pi.plugins.pi-subagents.cacheEntryPoint} >/dev/null
    test -z "$(find "$cache" -type f -newer "$TMPDIR/before-load" -print -quit)"
  )

  export PI_TEST_LOG="$TMPDIR/loaded.json"
  cd "$HOME"
  ${lib.getExe configured} --offline --no-session -p fixture
  ${lib.getExe pkgs.python3} - "$PI_TEST_LOG" <<'PY'
  import json, sys
  from pathlib import Path
  receipt = json.load(open(sys.argv[1]))
  roots = ${builtins.toJSON (map toString (lib.attrValues plugins))}
  for root, entry in zip(roots, receipt["extensions"], strict=True):
      assert Path(root) in Path(entry).parents and Path(entry).is_file(), (root, entry)
  assert {"subagent", "web_search", "fetch_content"} <= set(receipt["tools"]), receipt
  assert {"subagent_workflow", "subagent_mission", "subagent_schedule", "subagent_watchdog"}.isdisjoint(receipt["tools"]), receipt
  assert "system-prompt" in receipt["commands"], receipt
  PY
  rm "$PI_TEST_LOG"
  ${lib.getExe bare} -e ${probe}/index.ts --offline --no-session -p fixture
  ${lib.getExe pkgs.python3} - "$PI_TEST_LOG" <<'PY'
  import json, sys
  receipt = json.load(open(sys.argv[1]))
  assert receipt["extensions"] == [], receipt
  assert {"subagent", "web_search", "fetch_content"}.isdisjoint(receipt["tools"]), receipt
  assert "system-prompt" not in receipt["commands"], receipt
  PY

  EXA_API_KEY=fixture ${lib.getExe bare} -e ${searchProbe}/index.ts --offline --no-session -p fixture

  # Home Manager owns these files. Startup must preserve their contents and links.
  export PI_CODING_AGENT_DIR="$HOME/managed-agent"
  mkdir -p "$PI_CODING_AGENT_DIR" "$HOME/.config/agents"
  printf 'managed instructions' > "$HOME/.config/agents/AGENTS.md"
  ln -s "$HOME/.config/agents/AGENTS.md" "$PI_CODING_AGENT_DIR/AGENTS.md"
  ln -s ${home.home.file.".pi/agent/skills".source} "$PI_CODING_AGENT_DIR/skills"
  printf %s ${
    lib.escapeShellArg home.home.file.".pi/agent/.home-manager".text
  } > "$PI_CODING_AGENT_DIR/.home-manager"
  ${lib.getExe configured.configSync} ${managed} "$PI_CODING_AGENT_DIR"
  cp "$PI_CODING_AGENT_DIR/settings.json" "$TMPDIR/settings.json"
  cp "$PI_CODING_AGENT_DIR/keybindings.json" "$TMPDIR/keybindings.json"
  cp "$PI_CODING_AGENT_DIR/mcp.json" "$TMPDIR/mcp.json"
  for executable in ${lib.getExe configured} ${lib.getExe bare} ${lib.getExe configured}; do
    rm -f "$PI_TEST_LOG"
    flags=()
    if [ "$executable" = ${lib.getExe bare} ]; then
      flags=(-e ${probe}/index.ts)
    fi
    "$executable" "''${flags[@]}" --offline --no-session -p fixture
    test -s "$PI_TEST_LOG"
    cmp "$PI_CODING_AGENT_DIR/settings.json" "$TMPDIR/settings.json"
    cmp "$PI_CODING_AGENT_DIR/keybindings.json" "$TMPDIR/keybindings.json"
    cmp "$PI_CODING_AGENT_DIR/mcp.json" "$TMPDIR/mcp.json"
    test "$(readlink "$PI_CODING_AGENT_DIR/AGENTS.md")" = "$HOME/.config/agents/AGENTS.md"
    test "$(cat "$PI_CODING_AGENT_DIR/AGENTS.md")" = 'managed instructions'
    test -L "$PI_CODING_AGENT_DIR/skills"
    test -f "$PI_CODING_AGENT_DIR/skills/writing-well/SKILL.md"
    test ! -e "$PI_CODING_AGENT_DIR/skills/tavily-search"
    test -z "$(find "$PI_CODING_AGENT_DIR" -name '.dotfiles-backup.*')"
  done
  export PI_CODING_AGENT_DIR="$HOME/without-browser"
  ${lib.getExe withoutBrowser} --version
  if ${lib.getExe withoutBrowser} browser-prefetch >"$TMPDIR/browser.log" 2>&1; then
    echo 'Browser installation must be disabled' >&2
    exit 1
  fi
  grep -q 'Browser support is disabled' "$TMPDIR/browser.log"
  ${lib.getExe pkgs.python3} - <<'PY'
  import json, os
  from pathlib import Path
  config = json.loads((Path(os.environ["PI_CODING_AGENT_DIR"]) / "mcp.json").read_text())
  assert "playwright-lazy" not in config.get("mcpServers", {})
  PY
  touch "$out"
''
