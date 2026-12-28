{
  pkgs,
  pkgsUnstable,
  lib,
  config,
  ...
}:
let
  enabled = config.programs.aldur.codex.enable;
  sandboxCfg = config.programs.aldur.codex.sandbox;
  sandbox = sandboxCfg.enable && pkgs.stdenv.hostPlatform.isLinux;
  tomlFormat = pkgs.formats.toml { };
  tomlPython = pkgs.python3.withPackages (ps: [ ps.tomlkit ]);
  dotfilesSkills = import ../../../skills;
  skillTree = pkgs.linkFarm "codex-skills" dotfilesSkills;

  privacySettings = {
    analytics.enabled = false;
    feedback.enabled = false;
    otel = {
      exporter = "none";
      metrics_exporter = "none";
      trace_exporter = "none";
    };
  };
  privacySettingsFile = tomlFormat.generate "codex-privacy-config" privacySettings;

  codexSettings = privacySettings // {
    # The model catalog sets the summary to "none" for gpt-6-astra. Without a
    # summary, a session records only the encrypted reasoning, and agent-log
    # cannot show a thinking turn.
    model_reasoning_summary = "auto";

    tui = {
      alternate_screen = "never";
      status_line = [
        "current-dir"
        "git-branch"
        "project-name"
        "context-used"
        "used-tokens"
        "model-with-reasoning"
        "context-window-size"
      ];
      status_line_use_colors = true;
    };
  };
  codexSettingsFile = tomlFormat.generate "codex-config" config.programs.codex.writableSettings;

  # Prefer Codex's standalone release after `codex update`. The standalone
  # installer keeps its current release under ~/.codex; checking it directly
  # makes the downloaded version win even when ~/.local/bin is not on PATH.
  codex = pkgs.writeShellApplication {
    name = "codex";
    runtimeInputs = [ pkgs.curl ];
    text = ''
      standalone_root="$HOME/.codex/packages/standalone/current"
      for standalone in "$standalone_root/bin/codex" "$standalone_root/codex"; do
        if [ -x "$standalone" ]; then
          exec "$standalone" "$@"
        fi
      done

      # The Nix binary is not a self-managed installation, so its native
      # `codex update` cannot select an update method. Bootstrap the official
      # standalone installer here; later updates are handled by that release.
      if [ "$#" -gt 0 ] && [ "$1" = "update" ]; then
        curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 /bin/sh
        exit $?
      fi

      exec ${lib.getExe pkgsUnstable.codex} "$@"
    '';
  };

  # `codex-yolo` turns the native sandbox and approvals of codex off. The
  # agent sandbox supplies the filesystem allowlist and filters session
  # sockets for the entire agent process.
  codex-yolo = import ../yolo-script.nix {
    inherit pkgs;
    inherit (config.programs.agent-sandbox) launchPrefix;
    sandboxPackage = config.programs.agent-sandbox.package;
    agent = "codex";
    runtimeInputs = lib.optional sandbox pkgs.util-linux;
    client = pkgsUnstable.codex;
    describe = "Run codex in the sandbox, with no approvals and no native sandbox";
    inherit sandbox;
    text = ''
      if [ "''${#sandbox[@]}" -gt 0 ]; then
        login_check=${../agent-sandbox/launch.py}
        # Let the refresh finish if the terminal closes. Bash delays the
        # traps until the separate session exits.
        if [ -t 0 ]; then
          case "''${1-}" in
            login | logout | remote-control | help | -h | --help | -V | --version) ;;
            *)
              trap 'exit 129' HUP
              trap 'exit 0' INT
              setsid --wait "''${launch[@]}" "''${sandbox[@]}" \
                ${lib.getExe tomlPython} -I "$login_check" --check-login codex detached </dev/null
              trap - HUP INT
              login_check=
              ;;
          esac
        fi
        mode=(--sandboxed-yolo "$login_check")
      elif [ "''${1-}" = update ]; then
        cd "$HOME"
        exec "''${launch[@]}" codex "$@"
      else
        mode=(--yolo)
      fi
      if [ "''${1-}" = remote-control ]; then
        if [ "''${#sandbox[@]}" -eq 0 ]; then
          echo "codex-yolo: remote-control requires the agent sandbox" >&2
          exit 1
        fi
        # The foreground server rejects the CLI workspace profile.
        shift
        exec "''${launch[@]}" "''${sandbox[@]}" codex remote-control --no-daemon "$@"
      fi
      # Supply workspace trust after --workspace handling without rewriting
      # the shared user config.toml.
      exec "''${launch[@]}" "''${sandbox[@]}" ${lib.getExe tomlPython} -I ${./merge-codex-config.py} \
        "''${mode[@]}" codex --dangerously-bypass-approvals-and-sandbox "$@"
    '';
  };
in
{
  options.programs.codex.writableSettings = lib.mkOption {
    inherit (tomlFormat) type;
    default = { };
    description = "Codex settings merged into the writable config.toml during activation.";
  };

  options.programs.aldur.codex.managedHome =
    (import ../agent-sandbox/options.nix { inherit pkgs lib; }).managedHome "codex"
      {
        # Reuse the transcript index for this workspace. Keep diagnostic logs temporary.
        ".codex/config.toml" = tomlFormat.generate "sandbox-codex-config" (
          lib.recursiveUpdate {
            features.api_key_model_discovery = false;
          } config.programs.codex.writableSettings
          // {
            sqlite_home = "sessions/.sqlite";
            log_dir = "log";
          }
        );

        ".codex/AGENTS.md" = ../agents/AGENTS.md;
        ".agents/skills" = skillTree;
      };

  options.programs.aldur.codex.evalHarnesses = lib.mkOption {
    type = lib.types.attrsOf lib.types.package;
    readOnly = true;
    internal = true;
    description = ''
      Eval harnesses that run codex: `codex` with the home files of this
      module, `codex-bare` with only the telemetry opt-outs.
    '';
    default =
      let
        mk =
          bare:
          import ../eval-harness.nix { inherit pkgs lib; } {
            name = if bare then "codex-bare" else "codex";
            inherit (pkgsUnstable.codex) version;
            home =
              if bare then
                (pkgs.linkFarm "codex-bare-home" { ".codex/config.toml" = privacySettingsFile; })
              else
                config.programs.aldur.codex.managedHome;
            credentials = [ ".codex/auth.json" ];
            sessionDirs = [ ".codex/sessions" ];
            # From the codex binary: codex sends the value to the API unchecked.
            effortLevels = [
              "minimal"
              "low"
              "medium"
              "high"
              "xhigh"
              "max"
              "ultra"
            ];
            command = ''
              exec ${lib.getExe pkgsUnstable.codex} exec --json --model "$model" \
                --dangerously-bypass-approvals-and-sandbox --skip-git-repo-check \
                ''${effort:+--config "model_reasoning_effort=$effort"} \
                "$prompt"
            '';
            progress = ''
              if .type == "item.completed" then
                .item
                | if .type == "command_execution" then "command: \(.command)"
                  elif .type == "agent_message" then .text
                  elif .type == "file_change" then "files: \([.changes[].path] | join(", "))"
                  elif .type == "mcp_tool_call" then "\(.server)/\(.tool)"
                  elif .type == "web_search" then "search: \(.query)"
                  else empty end
              elif .type == "turn.failed" or .type == "error" then "error: \(.error.message // .message)"
              else empty end
            '';
            # input_tokens of codex include the cached tokens.
            usage = ''
              map(select(.type == "turn.completed") | .usage) as $u
              | {
                  input_tokens: ($u | map(.input_tokens - (.cached_input_tokens // 0)) | add),
                  cache_read_tokens: ($u | map(.cached_input_tokens // 0) | add),
                  cache_write_tokens: null,
                  output_tokens: ($u | map(.output_tokens) | add),
                  reasoning_tokens: ($u | map(.reasoning_output_tokens // 0) | add),
                  cost_usd: null,
                  # The JSON events do not name the model. The session files do.
                  models: null
                }
            '';
          };
      in
      {
        codex = mk false;
        codex-bare = mk true;
      };
  };

  # Keep config.toml writable: Codex stores runtime state such as project trust
  # in the same file. The activation below recursively merges these declarative
  # defaults into that state, with the Nix-managed values winning conflicts.
  config = lib.mkIf enabled {
    programs.agent-sandbox.launchers.codex = codex-yolo;
    programs.codex = {
      enable = true;
      package = null;
      writableSettings = codexSettings;
    };

    home = {
      file.".agents/skills".source = "${config.programs.aldur.codex.managedHome}/.agents/skills";

      activation.codexSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        target="$HOME/.codex/config.toml"
        if [[ -v DRY_RUN ]]; then
          echo "Would merge Codex settings from ${codexSettingsFile} into $target"
        else
          mkdir -p "$(dirname "$target")"
          ${lib.getExe tomlPython} ${./merge-codex-config.py} \
            ${codexSettingsFile} "$target"
        fi
      '';

      packages = [ codex ];
    };
  };
}
