{
  pkgs,
  inputs,
  lib,
  config,
  ...
}:
let
  enabled = config.programs.aldur.claude-code.enable;
  sandboxCfg = config.programs.aldur.claude-code.sandbox;
  sandbox = sandboxCfg.enable;
  jsonFormat = pkgs.formats.json { };
  cfg = config.programs.claude-code;
  dotfilesSkills = import ../../../skills;
  skillTree = pkgs.linkFarm "claude-skills" skillSources;

  # Keep this package's license allowance local to the module that installs it.
  claudePkgs = import inputs.nixpkgs-unstable {
    inherit (pkgs.stdenv.hostPlatform) system;
    config.allowUnfreePredicate = pkg: lib.getName pkg == "claude-code";
  };

  configDirRelative = lib.removePrefix "${config.home.homeDirectory}/" cfg.configDir;
  skillSources = lib.genAttrs config.programs.aldur.claude-code.skills (
    name: dotfilesSkills.${name} or "${pkgs.claude-skills}/skills/${name}"
  );
  enabledPlugins = lib.attrNames (
    lib.filterAttrs (_: on: on == true) (cfg.writableSettings.enabledPlugins or { })
  );
  duplicatePlugins = lib.filter (
    plugin: lib.elem (lib.head (lib.splitString "@" plugin)) config.programs.aldur.claude-code.skills
  ) enabledPlugins;

  claudeState = "${pkgs.python3}/bin/python3 -I ${./claude-state.py} --home \"$HOME\"";

  claude-statusline = pkgs.callPackage ../../../packages/claude-statusline {
    git = pkgs.gitMinimal-runtime;
  };

  needsPathPrefix = config.programs.aldur.claude-code.preferLocalInstallation;
  # Trust and model refresh must use the same private .claude.json as the client.
  claudeSession = pkgs.writeShellScript "claude-session" ''
    set -euo pipefail
    sandboxed=$1 online=$2 refresh=$3
    shift 3
    profile=.claude.json
    if [ "$sandboxed" -gt 0 ]; then
      profile=.claude/.claude.json
      export CLAUDE_CODE_DISABLE_AUTO_MEMORY=1
      export CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS=1
      case "''${1-}" in
        auth | --version | -v | --help | -h) ;;
        *)
          mode=interactive
          for arg in "$@"; do
            case "$arg" in -p | --print) mode=print ;; esac
          done
          CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 ${pkgs.python3}/bin/python3 -I ${../agent-sandbox/launch.py} --check-login claude "$mode"
          ;;
      esac
    fi
    refresh_stamp=""
    max_age=$((7 * 24 * 3600))

    refresh_due() {
      if [ "$sandboxed" -gt 0 ]; then
        [ "$refresh" -eq 1 ]
        return
      fi
      local version now stamp_data last_version="" last_at=""
      version=$(cd "$HOME" && claude --version 2>/dev/null | cut -d' ' -f1) || return 1
      [ -n "$version" ] || return 1
      now=$(date +%s)
      if [ "$refresh" -eq 0 ]; then
        stamp_data=$(${claudeState} read .claude/yolo-refresh) || exit 1
        read -r last_version last_at <<< "$stamp_data" || true
        # Bash arithmetic evaluates expressions. Accept only decimal timestamps.
        if [[ "$last_version" = "$version" && "$last_at" =~ ^[0-9]{1,10}$ ]]; then
          last_at=$((10#$last_at))
          (( last_at <= now && now - last_at < max_age )) && return 1
        fi
      fi
      refresh_stamp="$version $now"
    }

    # The refresh skips project hooks and MCP servers: it only needs the
    # startup fetch.
    if [ "$online" -eq 0 ] && refresh_due; then
      echo "claude-yolo: refreshing the model list" >&2
      if env -u CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC \
        DISABLE_AUTOUPDATER=1 ${pkgs.coreutils}/bin/timeout 15 claude \
        -p /model --strict-mcp-config --settings '{"disableAllHooks":true}' >/dev/null 2>&1; then
        if [ -n "$refresh_stamp" ]; then
          printf '%s\n' "$refresh_stamp" | ${claudeState} write .claude/yolo-refresh
        fi
      else
        echo "claude-yolo: model list refresh failed, using the cached list" >&2
      fi
    fi

    ${claudeState} --skip-empty update "$profile" ${lib.getExe pkgs.jq} --arg cwd "$PWD" \
      '.projects[$cwd].hasTrustDialogAccepted = true'
    export IS_SANDBOX=1 CLAUBBIT=1
    if [ "$online" -eq 1 ]; then
      unset CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC
    else
      export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
    fi
    exec claude --dangerously-skip-permissions "$@"
  '';

  claude-yolo = import ../yolo-script.nix {
    inherit pkgs;
    inherit (config.programs.agent-sandbox) launchPrefix;
    sandboxPackage = config.programs.agent-sandbox.package;
    agent = "claude";
    client = cfg.package;
    describe = "Run claude in the sandbox, with no permission prompts and no nonessential traffic";
    inherit sandbox;
    flags = {
      refresh = "Refresh the model list before the launch";
      online = "Keep the sandbox, but let nonessential traffic through (Remote Control works)";
    };
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      ${lib.optionalString needsPathPrefix ''export PATH="$HOME/.local/bin:$PATH"''}
      if [ "''${#sandbox[@]}" -eq 0 ] && [ "''${1-}" = update ]; then
        cd "$HOME"
        exec "''${launch[@]}" env -u DISABLE_AUTOUPDATER -u CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC claude "$@"
      fi
      exec "''${launch[@]}" "''${sandbox[@]}" ${claudeSession} "''${#sandbox[@]}" \
        "''${argc_online:-0}" "''${argc_refresh:-0}" "$@"
    '';
  };

  claudeSettings = jsonFormat.generate "claude-code-settings.json" cfg.writableSettings;

  claudeMcpConfig = jsonFormat.generate "claude-mcp.json" claudeDefaults;
  claudeDefaults = {
    mcpServers = {
      playwright-lazy = {
        command = lib.getExe (
          pkgs.writeShellScriptBin "claude-playwright-lazy" ''
            export PLAYWRIGHT_BROWSER_STATE_DIR="''${CLAUDE_CONFIG_DIR:-$HOME/.claude}/browser"
            exec ${lib.getExe pkgs.playwright-lazy} "$@"
          ''
        );
        args = [
          "--headless"
          "--isolated"
        ];
      };
    };
  };
in
{
  options = {
    programs = {
      claude-code.writableSettings = lib.mkOption {
        inherit (jsonFormat) type;
        default = { };
        description = ''
          Activation merges these settings into ~/.claude/settings.json.
          It replaces all user hooks with the declared hooks.
          Keep the file writable for Claude. Leave programs.claude-code.settings unset.
        '';
      };

      aldur.claude-code.managedHome =
        (import ../agent-sandbox/options.nix { inherit pkgs lib; }).managedHome "claude"
          {
            "${configDirRelative}/settings.json" = claudeSettings;
            ".claude.json" = jsonFormat.generate "claude-profile.json" (
              claudeDefaults
              // {
                hasCompletedOnboarding = true;
              }
            );
            "${configDirRelative}/CLAUDE.md" = ../agents/AGENTS.md;
            "${configDirRelative}/skills" = skillTree;
          };

      aldur.claude-code.evalHarnesses = lib.mkOption {
        type = lib.types.attrsOf lib.types.package;
        readOnly = true;
        internal = true;
        description = ''
          Eval harnesses that run claude: `claude` with the home files and MCP
          servers of this module, `claude-bare` with none of them.
        '';
        default =
          let
            mk =
              bare:
              import ../eval-harness.nix { inherit pkgs lib; } {
                name = if bare then "claude-bare" else "claude";
                inherit (claudePkgs.claude-code) version;
                home = if bare then pkgs.emptyDirectory else config.programs.aldur.claude-code.managedHome;
                credentials = [ "${configDirRelative}/.credentials.json" ];
                sessionDirs = [ "${configDirRelative}/projects" ];
                effortLevels = [
                  "low"
                  "medium"
                  "high"
                  "xhigh"
                  "max"
                ];
                command = ''
                  # Without these, the account syncs its skills, plugins, and claude.ai
                  # MCP servers into the run, part by part while the run continues.
                  export DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
                  exec ${lib.getExe claudePkgs.claude-code} -p "$prompt" --model "$model" \
                    --output-format stream-json --verbose --dangerously-skip-permissions \
                    --strict-mcp-config ${lib.optionalString (!bare) "--mcp-config ${claudeMcpConfig}"} \
                    ''${effort:+--effort "$effort"}
                '';
                progress = ''
                  if .type == "assistant" then
                    .message.content[]
                    | if .type == "tool_use" then
                        "\(.name): \(.input.command // .input.file_path // .input.pattern // .input.description // "")"
                      elif .type == "text" then .text
                      else empty end
                  elif .type == "result" then "result: \(.subtype)"
                  else empty end
                '';
                # The last result event has the totals for each model, subagents included.
                usage = ''
                  (map(select(.type == "result")) | last | .modelUsage // {} | [.[]]) as $m
                  | {
                      input_tokens: ($m | map(.inputTokens) | add),
                      cache_read_tokens: ($m | map(.cacheReadInputTokens) | add),
                      cache_write_tokens: ($m | map(.cacheCreationInputTokens) | add),
                      output_tokens: ($m | map(.outputTokens) | add),
                      reasoning_tokens: null,
                      cost_usd: ($m | map(.costUSD) | add),
                      models: (map(select(.type == "assistant") | .message.model) | unique | if . == [] then null else . end)
                    }
                '';
              };
          in
          {
            claude = mk false;
            claude-bare = mk true;
          };
      };
    };
  };

  config = {
    programs.agent-sandbox.launchers.claude = lib.mkIf enabled claude-yolo;
    programs.claude-code = lib.optionalAttrs enabled {
      inherit (config.programs.aldur.claude-code) enable;
      package = claudePkgs.claude-code;

      writableSettings = {
        "$schema" = "https://json.schemastore.org/claude-code-settings.json";
        theme = "dark";
        tui = "default";
        skipDangerousModePermissionPrompt = true;
        # Retain session transcripts effectively forever. Claude Code prunes
        # JSONL logs older than `cleanupPeriodDays` (default 30) at startup, and
        # there is no infinite sentinel — so set a 100-year horizon.
        cleanupPeriodDays = 36500;
        enabledPlugins = {
          "cc-plugin-you-should-know@builtin" = true;
        };
        statusLine = {
          type = "command";
          command = "${claude-statusline}/bin/claude-statusline";
        };
        # These apply to every `claude` invocation, sandboxed or not.
        env = {
          DISABLE_ERROR_REPORTING = "1";
          # Skip the "How is Claude doing this session?" surveys.
          CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY = "1";
          # Clone plugin marketplaces over HTTPS. This stops the
          # `ssh -T git@github.com` probe that a fresh install makes.
          # https://github.com/anthropics/claude-code/issues/21108
          CLAUDE_CODE_PLUGIN_PREFER_HTTPS = "1";
          CLAUDE_CODE_EXPERIMENTAL_CODE_MODE = "1";
        };
      };
    };

    home = {
      file."${cfg.configDir}/skills" = lib.mkIf enabled {
        source = "${config.programs.aldur.claude-code.managedHome}/${configDirRelative}/skills";
      };

      # Write settings and MCP config as writable files (not read-only symlinks).
      # The native claude binary from ~/.local/bin bypasses the Nix wrapper,
      # so MCP servers must be configured via ~/.claude.json directly.
      activation.claudeSettings = lib.mkIf enabled (
        # Create .claude with checked 0700 permissions before linkGeneration
        # creates the skills parents using the host's potentially permissive umask.
        lib.hm.dag.entryBetween [ "linkGeneration" ] [ "writeBoundary" ] ''
          if [[ -v DRY_RUN ]]; then
            echo "Would merge Claude settings into $HOME/.claude/settings.json and $HOME/.claude.json"
          else
            ${claudeState} merge ${lib.getExe pkgs.jq} ${claudeSettings} ${claudeMcpConfig}
          fi
        ''
      );

      # Re-create ~/.local/bin/claude symlink after an impermanence wipe by
      # pointing it at the highest version under ~/.local/share/claude/versions/.
      # No-op on first boot (before claude-code has installed itself).
      activation.claudeSymlink = lib.mkIf enabled (
        lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          versionsDir="$HOME/.local/share/claude/versions"
          if [ -d "$versionsDir" ]; then
            latest=$(ls -v "$versionsDir" 2>/dev/null | tail -n1 || true)
            if [ -n "''${latest:-}" ]; then
              $DRY_RUN_CMD mkdir -p "$HOME/.local/bin"
              $DRY_RUN_CMD ln -sfn "$versionsDir/$latest" "$HOME/.local/bin/claude"
            fi
          fi
        ''
      );
    };

    # The upstream HM module creates a read-only symlink for settings.json when
    # `programs.claude-code.settings` is non-empty, which conflicts with our
    # activation-based merge that keeps the file writable (claude-code writes to it
    # at runtime). Catch this early so the conflict doesn't silently swallow settings.
    assertions = lib.mkIf enabled [
      {
        assertion = cfg.settings == { };
        message = ''
          Do not set `programs.claude-code.settings` directly — it creates a
          read-only symlink that conflicts with the activation-based writable
          settings.json. Use `programs.claude-code.writableSettings` instead.
        '';
      }
      {
        assertion = duplicatePlugins == [ ];
        message = ''
          These plugins have the name of a skill in
          `programs.aldur.claude-code.skills`, thus Claude Code loads the
          skill two times: ${lib.concatStringsSep ", " duplicatePlugins}.
          Remove the skill from the list or disable the plugin.
        '';
      }
    ];
  };
}
