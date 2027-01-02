{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.aldur.antigravity;
  statusLine = pkgs.callPackage ../../../packages/claude-statusline {
    git = pkgs.gitMinimal-runtime;
  };
  bell = {
    type = "command";
    command = toString (
      pkgs.writeShellScript "agy-bell" ''
        if ${lib.getExe pkgs.jq} -e '
          (.hookEventName == "PreToolUse" and .toolCall.name == "ask_question") or
          (.hookEventName == "Stop" and .fullyIdle == true and
           .conversationId != null and .conversationId == .rootConversationId and
           (.terminationReason == "NO_TOOL_CALL" or .terminationReason == "TERMINAL_STEP_TYPE"))
        ' >/dev/null; then
          printf '\a' > "$HOME/.gemini/antigravity-cli/bell"
        fi
      ''
    );
  };
  hooks = builtins.toJSON {
    bell = {
      PreToolUse = [
        {
          matcher = "ask_question";
          hooks = [ bell ];
        }
      ];
      Stop = [ bell ];
    };
  };
  onboarding = builtins.toJSON {
    consumerOnboardingComplete = true;
    enterpriseOnboardingComplete = true;
    onboardingComplete = true;
  };
  clients = import inputs.nixpkgs-unstable {
    inherit (pkgs.stdenv.hostPlatform) system;
    config.allowUnfreePredicate = pkg: lib.getName pkg == "antigravity-cli";
  };
in
{
  programs.agent-sandbox.launchers.agy = lib.mkIf cfg.enable (
    import ../agent-launcher {
      inherit pkgs;
      inherit (config.programs.agent-sandbox) launchPrefix;
      sandboxPackage = config.programs.agent-sandbox.package;
      sandbox = cfg.sandbox.enable;
      agent = "agy";
      client = clients.antigravity-cli;
      describe = "Run Google Antigravity CLI without permission prompts in the sandbox";
      update = ./update.nix;
      command = toString (
        pkgs.writeShellScript "agy-sandbox" ''
          set -e
          profile="$HOME/.gemini/antigravity-cli"
          ${pkgs.coreutils}/bin/mkdir -p "$profile/cache"
          if [[ -t 0 && -t 1 ]]; then
            # Hooks cannot open /dev/tty in the sandbox. Keep the pipe open until agy exits.
            ${pkgs.coreutils}/bin/mkfifo "$profile/bell"
            ${pkgs.coreutils}/bin/cat "$profile/bell" &
            exec 9>"$profile/bell"
            ${pkgs.coreutils}/bin/mkdir -p "$HOME/.gemini/config"
            printf '%s\n' ${lib.escapeShellArg hooks} > "$HOME/.gemini/config/hooks.json"
          fi
          printf '%s\n' ${lib.escapeShellArg onboarding} > "$profile/cache/onboarding.json"
          ${lib.getExe pkgs.jq} -n --arg workspace "$PWD" \
            --arg command "${lib.getExe statusLine}" \
            '{
              trustedWorkspaces: [$workspace],
              statusLine: {type: "command", command: $command},
              notifications: false,
              showFeedbackSurvey: false
            }' > "$profile/settings.json"
          exec agy --dangerously-skip-permissions "$@"
        ''
      );
      hostCommand = "agy";
    }
  );
}
