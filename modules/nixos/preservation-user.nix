{
  config,
  lib,
  ...
}:
let
  cfg = config.aldur.preservation-user;
  paths = import ../shared/preservation-paths.nix;

  persistedDirs =
    paths.base
    ++ lib.optionals cfg.persistLazyvim paths.lazyvim
    ++ lib.optionals cfg.persistLlm paths.llm
    ++ lib.optionals cfg.persistClaudeCode paths.claudeDirectories
    ++ lib.optionals cfg.persistCodex paths.codexDirectories;
in
{
  options.aldur.preservation-user = {
    enable = lib.mkEnableOption "preservation for the primary user";

    username = lib.mkOption {
      type = lib.types.str;
      # `or "aldur"` so the exported module still evaluates standalone, where
      # modules/shared/options.nix (which declares mainUser) isn't imported.
      default = config.mainUser or "aldur";
      description = "User whose home directory is preserved into /persist.";
    };

    persistClaudeCode = lib.mkOption {
      type = lib.types.bool;
      default = config.programs.aldur.claude-code.enable or false;
      description = "Persist Claude Code state (.claude, .claude.json).";
    };

    persistCodex = lib.mkOption {
      type = lib.types.bool;
      default = config.programs.aldur.codex.enable or false;
      description = "Persist Codex state and credentials (.codex).";
    };

    persistLazyvim = lib.mkOption {
      type = lib.types.bool;
      default = config.home-manager.users.${cfg.username}.programs.aldur.lazyvim.enable or false;
      description = "Persist LazyVim state.";
    };

    persistLlm = lib.mkOption {
      type = lib.types.bool;
      # programs.llm is a home-manager option (modules/home/llm.nix), so
      # the source-of-truth lives under home-manager.users.<u>.programs.llm.
      # `or false` keeps eval working on hosts that don't import HM.
      default = config.home-manager.users.${cfg.username}.programs.llm.enable or false;
      description = "Persist datasette llm config (~/.config/io.datasette.llm).";
    };
  };

  config = lib.mkIf cfg.enable {
    preservation.preserveAt."/persist".users.${cfg.username} = {
      commonMountOptions = [ "x-gvfs-hide" ];
      directories = persistedDirs;
      files = lib.optionals cfg.persistClaudeCode paths.claudeFiles;
    };

    # Preservation creates the intermediate directories inside the home.
    systemd.tmpfiles.settings.preservation."/home/${cfg.username}".d = {
      user = cfg.username;
      group = "users";
      mode = "0700";
    };

    # user@.service must wait for home-manager activation; otherwise user
    # services start against a half-built home dir.
    systemd.services."user@" = {
      overrideStrategy = "asDropin";
      after = [ "home-manager-${cfg.username}.service" ];
      wants = [ "home-manager-${cfg.username}.service" ];
      serviceConfig.TimeoutStartSec = "90";
    };
  };
}
