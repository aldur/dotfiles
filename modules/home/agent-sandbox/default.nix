# Install one command for all agents and for arbitrary development tools.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  agents = config.programs.aldur;
  instructionsDirectory =
    let
      directory = config.programs.agent-instructions.directory;
      homePrefix = "${config.home.homeDirectory}/";
    in
    if lib.hasPrefix homePrefix directory then
      "~/${lib.removePrefix homePrefix directory}"
    else
      directory;
  profile = cfg: {
    runtimeAllowlist = cfg.extraRuntimeDirAllowlist;
    inherit (cfg)
      extraDbusTalk
      allowNixDaemon
      allowDocker
      allowJournal
      network
      extraEnvironmentAllowlist
      ;
    inherit (cfg.filesystem) readOnlyPaths readWritePaths;
  };

  package = import ./package.nix { inherit pkgs lib; } {
    profiles =
      lib.optionalAttrs agents.codex.enable {
        codex = profile agents.codex.sandbox // {
          stateKind = "codex";
          agentReadOnlyPaths = [
            "~/.codex/packages"
            "~/.agents/skills"
            instructionsDirectory
          ];
        };
      }
      // lib.optionalAttrs agents.claude-code.enable {
        claude = profile agents.claude-code.sandbox // {
          stateKind = "claude";
          agentReadOnlyPaths = [
            "~/.local/share/claude/versions"
            instructionsDirectory
          ];
        };
      }
      // lib.optionalAttrs config.programs.pi.enable {
        pi = profile config.programs.pi.sandbox // {
          stateKind = "pi";
          stateDirEnv = "PI_CODING_AGENT_DIR";
          extraEnvironmentAllowlist = [
            "LLAMA_BASE_URL"
            "LLAMA_API_KEY"
            "PI_OPENAI_BASE_URL"
            "PI_OPENAI_API_KEY"
            "PI_OPENAI_PROFILE"
            "PI_SUBAGENT_CONCURRENCY"
            "PI_SUBAGENT_MAX_TASKS"
          ] ++ config.programs.pi.sandbox.extraEnvironmentAllowlist;
          agentReadOnlyPaths = [ instructionsDirectory ];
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
