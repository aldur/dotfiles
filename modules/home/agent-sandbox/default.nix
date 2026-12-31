# Install one command for all agents and for arbitrary development tools.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  agents = config.programs.aldur;
  sandbox = config.programs.agent-sandbox;
  profile = cfg: {
    runtimeAllowlist = cfg.extraRuntimeDirAllowlist;
    inherit (cfg)
      extraDbusTalk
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
      // lib.optionalAttrs agents.antigravity.enable {
        agy = profile agents.antigravity.sandbox // { stateKind = "agy"; };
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
          scopedAuth = true;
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
    default = package // {
      clients = lib.mapAttrs (_: launcher: launcher.client) sandbox.launchers;
    };
    description = "Shared sandbox command, including the enabled agents' mount profiles.";
  };

  config.home = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
    packages = lib.optional (sandbox.launchers != { }) sandbox.package;

    # A new nested repository can override the host's global Git settings.
    sessionVariables = {
      GIT_CONFIG_COUNT = "2";
      GIT_CONFIG_KEY_0 = "core.fsmonitor";
      GIT_CONFIG_VALUE_0 = "false";
      GIT_CONFIG_KEY_1 = "core.hooksPath";
      GIT_CONFIG_VALUE_1 = "/dev/null";
    };
  };
}
