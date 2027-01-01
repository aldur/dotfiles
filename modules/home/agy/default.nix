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
          printf '%s\n' ${lib.escapeShellArg onboarding} > "$profile/cache/onboarding.json"
          ${lib.getExe pkgs.jq} -n --arg workspace "$PWD" \
            --arg command "${lib.getExe statusLine}" \
            '{
              trustedWorkspaces: [$workspace],
              statusLine: {type: "command", command: $command},
              notifications: true
            }' > "$profile/settings.json"
          exec agy --dangerously-skip-permissions "$@"
        ''
      );
      hostCommand = "agy";
    }
  );
}
