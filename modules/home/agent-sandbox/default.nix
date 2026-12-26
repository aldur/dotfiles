# Install one command for all agents and for arbitrary development tools.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  agents = config.programs.aldur;
  profile = cfg: {
    runtimeAllowlist = cfg.extraRuntimeDirAllowlist;
    inherit (cfg)
      extraDbusTalk
      allowNixDaemon
      allowDocker
      allowJournal
      network
      allowedHosts
      extraEnvironmentAllowlist
      ;
    inherit (cfg.filesystem) readOnlyPaths readWritePaths;
  };

  package = import ./package.nix { inherit pkgs lib; } {
    profiles =
      lib.optionalAttrs agents.codex.enable {
        codex = profile agents.codex.sandbox // {
          stateKind = "codex";
          managedHome = agents.codex.managedHome;
        };
      }
      // lib.optionalAttrs agents.claude-code.enable {
        claude = profile agents.claude-code.sandbox // {
          stateKind = "claude";
          managedHome = agents.claude-code.managedHome;
        };
      }
      // lib.optionalAttrs config.programs.pi.enable {
        pi = profile config.programs.pi.sandbox // {
          stateKind = "pi";
          managedHome = config.programs.pi.managedHome;
          stateDirEnv = "PI_CODING_AGENT_DIR";
          extraEnvironmentAllowlist = [
            "LLAMA_BASE_URL"
            "LLAMA_API_KEY"
            "PI_OPENAI_BASE_URL"
            "PI_OPENAI_API_KEY"
            "PI_OPENAI_PROFILE"
            "PI_SUBAGENT_CONCURRENCY"
            "PI_SUBAGENT_MAX_TASKS"
          ]
          ++ config.programs.pi.sandbox.extraEnvironmentAllowlist;
        };
      };
  };
in
{
  options.programs.agent-sandbox.package = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    internal = true;
    default = package;
    description = "Shared sandbox command, including the enabled agents' mount profiles.";
  };

  config.home.packages = lib.optionals pkgs.stdenv.hostPlatform.isLinux [
    config.programs.agent-sandbox.package
  ];
}
