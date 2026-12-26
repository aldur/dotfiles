{
  pkgs,
  self,
  inputs,
}:
let
  mkHome =
    settings:
    self.lib.mkHome {
      system = pkgs.stdenv.hostPlatform.system;
      profile = "headless";
      modules = [
        {
          programs.claude-code.writableSettings = settings;
          programs.aldur = {
            lazyvim.enable = false;
            claude-code.enable = true;
          };
        }
      ];
    };
  home = mkHome { hooks.Stop = [ { hooks = [ { command = "declared"; } ]; } ]; };
  activation = activate home;
  # Execute the real settings and file-linking steps in Home Manager's order.
  # A small generation fixture avoids activating unrelated services/packages.
  activate =
    home:
    pkgs.writeShellScript "claude-activation-test" ''
      set -e
      ${home.config.lib.bash.initHomeManagerLib}
      ${pkgs.lib.concatMapStringsSep "\n" (entry: entry.data) (
        builtins.filter (
          entry:
          builtins.elem entry.name [
            "checkLinkTargets"
            "claudeSettings"
            "linkGeneration"
          ]
        ) (inputs.home-manager.lib.hm.dag.topoSort home.config.home.activation).result
      )}
    '';
in
pkgs.runCommand "claude-state-test" { nativeBuildInputs = [ pkgs.gettext ]; } ''
  ${pkgs.python3}/bin/python3 ${./claude-state.py} ${../claude-state.py} ${pkgs.jq}/bin/jq
  ${pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
    export HOME=$TMPDIR/home
    mkdir -m 700 "$HOME"
    export newGenPath=$TMPDIR/generation
    mkdir -p "$newGenPath/home-files/.claude"
    ln -s ${
      home.config.home.file."${home.config.programs.claude-code.configDir}/skills".source
    } "$newGenPath/home-files/.claude/skills"

    # Ubuntu's user-private-group defaults expose the activation ordering bug.
    umask 0002
    ${activation}
    test "$(stat -c %a "$HOME/.claude")" = 700
    test "$(stat -c %a "$HOME/.claude/settings.json")" = 600
    test -L "$HOME/.claude/skills"
    test -f "$HOME/.claude/skills/frontend-design/SKILL.md"
    if touch "$HOME/.claude/skills/unmanaged"; then exit 1; fi
    ${pkgs.jq}/bin/jq -e '.theme == "dark"' "$HOME/.claude/settings.json"
    touch -d @1 "$HOME/.claude/settings.json" "$HOME/.claude.json"
    chmod 644 "$HOME/.claude.json"
    ${activation}
    test "$(stat -c %Y "$HOME/.claude/settings.json")" = 1
    test "$(stat -c %Y "$HOME/.claude.json")" = 1
    test "$(stat -c %a "$HOME/.claude.json")" = 600
    test ! -e "$HOME/.claude/plugins"

    cat > "$HOME/.claude/settings.json" <<'JSON'
    {"env":{"LOCAL":"kept"},"hooks":{"Stop":[{"hooks":[{"command":"local"}]}],
                                      "SessionStart":[{"hooks":[{"command":"stale"}]}]}}
    JSON
    ${activation}
    ${activation}
    ${pkgs.jq}/bin/jq -e --slurpfile declared \
      ${home.config.programs.aldur.claude-code.managedHome}/.claude/settings.json '
      .hooks == $declared[0].hooks and
      [.hooks.Stop[].hooks[].command] == ["declared"] and .env.LOCAL == "kept"
    ' "$HOME/.claude/settings.json"

    ${activate (mkHome { })}
    ${pkgs.jq}/bin/jq -e '(has("hooks") | not) and .env.LOCAL == "kept"' "$HOME/.claude/settings.json"

    # Dry runs must not create state or skill links in an empty home.
    export HOME=$TMPDIR/dry-home
    mkdir -m 700 "$HOME"
    DRY_RUN=1 ${activation}
    test ! -e "$HOME/.claude"
    test ! -e "$HOME/.claude.json"
    umask 0022
  ''}
  touch "$out"
''
