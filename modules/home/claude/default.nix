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

  # Keep this package's license allowance local to the module that installs it.
  claudePkgs = import inputs.nixpkgs-unstable {
    inherit (pkgs.stdenv.hostPlatform) system;
    config.allowUnfreePredicate = pkg: lib.getName pkg == "claude-code";
  };

  inherit (cfg) nixManagedHookMarkers;
  configDirRelative = lib.removePrefix "${config.home.homeDirectory}/" cfg.configDir;
  skillsDir = "${cfg.configDir}/skills";
  # Activation runs with HOME set, also when the checks use a scratch home.
  skillsTarget = ''"$HOME"/${lib.escapeShellArg "${configDirRelative}/skills"}'';
  skillSources = lib.genAttrs config.programs.aldur.claude-code.skills (
    name: dotfilesSkills.${name} or "${pkgs.claude-skills}/skills/${name}"
  );
  enabledPlugins = lib.attrNames (
    lib.filterAttrs (_: on: on == true) (cfg.writableSettings.enabledPlugins or { })
  );
  duplicatePlugins = lib.filter (
    plugin: lib.elem (lib.head (lib.splitString "@" plugin)) config.programs.aldur.claude-code.skills
  ) enabledPlugins;
  # Claude Code ships the @builtin plugins.
  pluginsToInstall = lib.filter (plugin: !lib.hasSuffix "@builtin" plugin) enabledPlugins;
  # Upstream sets this session variable only for a non-default configDir.
  # Activation does not load the session variables.
  configDirEnv = lib.optionalString (
    config.home.sessionVariables ? CLAUDE_CONFIG_DIR
  ) "CLAUDE_CONFIG_DIR=${lib.escapeShellArg config.home.sessionVariables.CLAUDE_CONFIG_DIR}";
  # `claude plugin marketplace add` takes a GitHub repo, a URL, or a path.
  marketplaceSources = lib.mapAttrsToList (
    _: { source, ... }: source.repo or source.url or source.path
  ) (cfg.writableSettings.extraKnownMarketplaces or { });

  # jq filter: deep-merge objects, but for `.hooks.<event>` arrays strip any
  # existing entries whose hook command contains a Nix-managed marker, then
  # concatenate. Existing entries equal to a Nix entry are also dropped, so
  # the merge stays idempotent for hooks without a marker. No-op for files
  # without `.hooks`.
  hooksAwareMerge = ''
    def is_managed:
      (.hooks // []) | any(
        (.command // "") as $c
        | any($managed[]; . as $m | $c | contains($m))
      );
    def strip_managed(h):
      (h // {})
      | with_entries(.value |= map(select(is_managed | not)))
      | with_entries(select(.value | length > 0));
    def merge_hooks($a; $b):
      (($a | keys) + ($b | keys) | unique) as $ks
      | reduce $ks[] as $k ({}; .[$k] = ((($a[$k] // []) - ($b[$k] // [])) + ($b[$k] // [])));
    .[0] as $e | .[1] as $n
    | ($e * $n)
    | (strip_managed($e.hooks)) as $eh
    | (merge_hooks($eh; ($n.hooks // {}))) as $merged
    | if $merged == {} then del(.hooks) else .hooks = $merged end
  '';

  claudeState = "${pkgs.python3}/bin/python3 -I ${./claude-state.py} --home \"$HOME\"";

  # Helper: merge a Nix-generated JSON file into an existing file at activation.
  # Existing keys are preserved; Nix-managed keys take precedence on conflict.
  # Checked descriptor-based writes preserve persistence bind mounts.
  #
  # A dry run must never invoke the writing helper.
  mergeJsonActivation = name: target: source: ''
    if [[ -v DRY_RUN ]]; then
      echo "Would merge ${name} from ${source} into $HOME/${target}"
    else
      ${claudeState} update ${lib.escapeShellArg target} ${lib.getExe pkgs.jq} \
        --argjson managed ${lib.escapeShellArg (builtins.toJSON nixManagedHookMarkers)} \
        -s ${lib.escapeShellArg hooksAwareMerge} \
        - ${source}
    fi
  '';

  claude-statusline = pkgs.callPackage ../../../packages/claude-statusline {
    git = pkgs.gitMinimal-runtime;
  };

  # Pre-accept the workspace trust dialog so trust-gated features
  # (e.g. statusLine) render under `claude-yolo`. Uses checked writes so the
  # underlying inode is preserved (impermanence bind-mounts ~/.claude.json).
  claude-trust-cwd = pkgs.writeShellScript "claude-trust-cwd" ''
    set -euo pipefail
    workspace=''${1:-$PWD}
    case "$workspace" in
      '~') workspace=$HOME ;;
      '~/'*) workspace="$HOME/''${workspace:2}" ;;
    esac
    workspace=$(realpath -ms -- "$workspace")
    ${claudeState} --skip-empty update .claude.json ${lib.getExe pkgs.jq} --arg cwd "$workspace" \
      '.projects[$cwd].hasTrustDialogAccepted = true'
  '';

  needsPathPrefix = config.programs.aldur.claude-code.preferLocalInstallation;
  # `claude-yolo` runs claude with nonessential traffic off. The env below:
  # IS_SANDBOX lets `--dangerously-skip-permissions` run as root.
  # CLAUBBIT skips the trust, MCP, and CLAUDE.md dialogs.
  # CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS skips the prompt for
  # `rm` on critical paths and for commands that the parser cannot check,
  # also in subagents. Only the sandbox gets it: there, `rm` can remove only
  # the paths that the sandbox mounts writable.
  # CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC also turns off telemetry,
  # the feature flag fetch, and the auto-updater. Remote Control needs
  # the flag fetch, so it stays off. It also skips the bootstrap request
  # that lists the models of the account, so claude only sees the models
  # cached in ~/.claude.json. The wrapper refreshes that cache with one
  # short run without the variable when the claude version changed or
  # the last refresh is older than a week. `claude -p /model` does the
  # startup fetch and exits with no inference call, in about a second.
  # A failed model fetch never blocks the launch; unsafe state fails closed.
  claude-yolo = import ../yolo-script.nix {
    inherit pkgs;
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
      if [ "''${1-}" = update ]; then
        exec env -u DISABLE_AUTOUPDATER -u CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC claude "$@"
      fi
      if [ "''${#sandbox[@]}" -gt 0 ]; then
        sandbox=(
          "''${sandbox[@]:0:''${#sandbox[@]}-1}"
          --env IS_SANDBOX --env CLAUBBIT --env CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS
          --env CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC --env DISABLE_AUTOUPDATER --
        )
        export CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS=1
      fi
      refresh_stamp=""
      max_age=$((7 * 24 * 3600))

      refresh_due() {
        local version now stamp_data last_version="" last_at=""
        version=$(claude --version 2>/dev/null | cut -d' ' -f1) || return 1
        [ -n "$version" ] || return 1
        now=$(date +%s)
        if [ "''${argc_refresh:-0}" -eq 0 ]; then
          stamp_data=$(${claudeState} read .claude/yolo-refresh) || exit 1
          read -r last_version last_at <<< "$stamp_data" || true
          # The sandbox can write this stamp. Bound decimal input before Bash
          # arithmetic (which otherwise interprets expressions), avoiding overflow.
          if [[ "$last_version" = "$version" && "$last_at" =~ ^[0-9]{1,10}$ ]]; then
            last_at=$((10#$last_at))
            (( last_at <= now && now - last_at < max_age )) && return 1
          fi
        fi
        refresh_stamp="$version $now"
      }

      # The refresh skips project hooks and MCP servers: it only needs the
      # startup fetch.
      if [ "''${argc_online:-0}" -eq 0 ] && refresh_due; then
        echo "claude-yolo: refreshing the model list" >&2
        if env -u CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC \
          DISABLE_AUTOUPDATER=1 timeout 15 "''${sandbox[@]}" claude \
          -p /model --strict-mcp-config --settings '{"disableAllHooks":true}' >/dev/null 2>&1; then
          printf '%s\n' "$refresh_stamp" | ${claudeState} write .claude/yolo-refresh
        else
          echo "claude-yolo: model list refresh failed, using the cached list" >&2
        fi
      fi

      ${claude-trust-cwd} "''${argc_workspace:-$PWD}"
      export IS_SANDBOX=1 CLAUBBIT=1
      if [ "''${argc_online:-0}" -eq 1 ]; then
        unset CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC
      else
        export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
      fi
      exec "''${sandbox[@]}" claude --dangerously-skip-permissions "$@"
    '';
  };

  claudeSettings = jsonFormat.generate "claude-code-settings.json" cfg.writableSettings;

  claudeMcpConfig = jsonFormat.generate "claude-mcp.json" {
    mcpServers = {
      playwright-lazy = {
        command = lib.getExe (pkgs.writeShellScriptBin "claude-playwright-lazy" ''
          export PLAYWRIGHT_BROWSER_STATE_DIR="''${CLAUDE_CONFIG_DIR:-$HOME/.claude}/browser"
          exec ${lib.getExe pkgs.playwright-lazy} "$@"
        '');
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
          Settings merged into ~/.claude/settings.json as a writable file
          (not a read-only symlink). Any module can contribute to this option
          and the module system deep-merges all contributions.

          Do NOT use the upstream `programs.claude-code.settings` option — it
          creates a read-only symlink that claude-code cannot write to at runtime.
        '';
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
                home = lib.optionalAttrs (!bare) (
                  {
                    "${configDirRelative}/settings.json" = claudeSettings;
                    ".claude.json" = claudeMcpConfig;
                    "${configDirRelative}/CLAUDE.md" = ../agents/AGENTS.md;
                  }
                  // lib.mapAttrs' (name: lib.nameValuePair "${configDirRelative}/skills/${name}") skillSources
                );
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

      claude-code.nixManagedHookMarkers = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = ''
          Substrings identifying hook commands wired via Nix. On activation,
          any entry in ~/.claude/settings.json whose hook command contains one
          of these substrings is stripped before the Nix-generated entries are
          merged in, so:
            - hooks contributed by other modules are preserved untouched
            - dropping a hook from Nix removes it on next activation
            - Nix store path churn doesn't accumulate duplicates
          Substring match is used because writeShellScript paths include a
          content hash that changes on every rebuild. Hosts wiring their own
          hooks via `writableSettings.hooks` should contribute the relevant
          substrings here so their stale generations get reclaimed.
        '';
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
          "frontend-design@claude-plugins-official" = true;
        };
        # Same value that `claude plugin marketplace add` writes.
        extraKnownMarketplaces.claude-plugins-official.source = {
          source = "github";
          repo = "anthropics/claude-plugins-official";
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
      # NOTE: `home.file` instead of `skills` to enable cross-platform evaluation used in checks.
      file = lib.mkIf enabled (
        lib.mapAttrs' (
          name: source:
          lib.nameValuePair "${skillsDir}/${name}" {
            inherit source;
            # Claude also writes server-synced skills into skills/synced/.
            recursive = true;
          }
        ) skillSources
      );

      # Write settings and MCP config as writable files (not read-only symlinks).
      # The native claude binary from ~/.local/bin bypasses the Nix wrapper,
      # so MCP servers must be configured via ~/.claude.json directly.
      activation.claudeSettings = lib.mkIf enabled (
        # Create .claude with checked 0700 permissions before linkGeneration
        # creates the skills parents using the host's potentially permissive umask.
        lib.hm.dag.entryBetween [ "linkGeneration" ] [ "writeBoundary" ] ''
          ${mergeJsonActivation "settings" ".claude/settings.json" claudeSettings}
          ${mergeJsonActivation "mcp" ".claude.json" claudeMcpConfig}
        ''
      );

      # Claude Code watches the skills directory only if it exists when the
      # session starts. Make sure that it exists, also with no Nix skills.
      activation.claudeSkillsDir = lib.mkIf enabled (
        lib.hm.dag.entryAfter [ "linkGeneration" ] ''
          run mkdir -p $VERBOSE_ARG ${skillsTarget}
        ''
      );

      # Install the plugins that Nix enables. A new host has none of them.
      # Both commands do nothing when their target is already on disk.
      # Without network, activation continues and the next one tries again.
      activation.claudePlugins = lib.mkIf enabled (
        lib.hm.dag.entryAfter [ "claudeSettings" "claudeSymlink" ] ''
          # Use the claude that the sessions use, on the state that they use.
          claude=${lib.getExe cfg.package}
          ${lib.optionalString needsPathPrefix ''
            if [ -x "$HOME/.local/bin/claude" ]; then claude=$HOME/.local/bin/claude; fi
          ''}
          # Claude Code clones the marketplaces with git.
          claudePlugin() {
            run --silence env PATH="${pkgs.gitMinimal}/bin:$PATH" \
              ${configDirEnv} CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 ${pkgs.coreutils}/bin/timeout 120 \
              "$claude" plugin "$@" </dev/null \
              || warnEcho "Could not do 'claude plugin $*'. Run it to see the error."
          }
          for source in ${lib.escapeShellArgs marketplaceSources}; do
            claudePlugin marketplace add "$source"
          done
          for plugin in ${lib.escapeShellArgs pluginsToInstall}; do
            claudePlugin install --scope user "$plugin"
          done
        ''
      );

      # Claude Code loads a skill once for each source that supplies it.
      # On a new host, an enabled plugin can also be missing.
      # The account sync and `/plugin enable` change outside Nix, thus
      # examine the real files and only warn.
      activation.claudeSkillsCheck = lib.mkIf enabled (
        lib.hm.dag.entryAfter [ "claudeSettings" "claudeSkillsDir" "claudePlugins" ] ''
          if findings=$(${pkgs.python3}/bin/python3 -I ${./check-skills-plugins.py} \
            "$HOME"/${lib.escapeShellArg configDirRelative}); then
            [ -z "$findings" ] || warnEcho "$findings"
          else
            warnEcho "Could not examine the Claude Code skills and plugins"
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
