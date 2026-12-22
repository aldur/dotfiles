# Build an `<agent>-yolo` script: the agent without permission prompts, in
# the agent sandbox when it is enabled. Wrapper flags come first; everything
# after them goes to the agent. `--no-sandbox` runs the agent on the host
# for one launch, with a warning.
#
# `text` runs after the argument parsing. It launches the agent with the
# `sandbox` array in front: `exec "''${sandbox[@]}" codex "$@"`. The array
# is empty on the host. Each wrapper flag is available as `argc_<flag>`.
{
  pkgs,
  lib,
  config,
}:
{
  agent,
  describe,
  sandbox,
  flags ? { },
  runtimeInputs ? [ ],
  text,
}:
let
  sandboxed = sandbox && pkgs.stdenv.hostPlatform.isLinux;
  allFlags = flags // {
    no-sandbox = "Run on the host, outside the agent sandbox";
  };
  sandboxFlags = {
    git-write = "Allow Git metadata writes for this launch (including hooks/config)";
    kvm = "Forward /dev/kvm for hardware-accelerated virtual machines";
    tun = "Forward /dev/net/tun for nested private networks";
    vsock = "Forward /dev/vhost-vsock for VM communication";
    gpu = "Forward /dev/dri/renderD128 and Vulkan driver manifests";
    docker = "Allow access to the current user's rootless Docker daemon";
    journal = "Allow read-only access to the host systemd journal";
  };
  options = {
    profile = "<NAME> Mount profile (default: ${agent})";
    network = "<MODE> Network mode: private or host (default: profile setting)";
    workspace = "<DIR> Writable workspace (default: launch directory)";
    "ro*" = "<PATH> Additional existing read-only file or directory";
    "rw*" = "<PATH> Additional existing writable file or directory";
    "env*" = "<NAME> Additional inherited environment variable (repeatable)";
    "hide*" = "<PATH> Existing file or directory to show empty (repeatable)";
  };
  optionNames = map (name: lib.removeSuffix "*" name) (lib.attrNames options);
  names = lib.attrNames allFlags;
  variables = map (name: "argc_" + lib.replaceStrings [ "-" ] [ "_" ] name) names;
in
pkgs.writeArgcApplication {
  name = "${agent}-yolo";
  inherit runtimeInputs;
  passthru = {
    wrapperFlags = names ++ lib.attrNames sandboxFlags;
    wrapperOptions = optionNames;
  };
  text = ''
    # @describe ${describe}
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: description: "# @flag --${name} ${description}") (allFlags // sandboxFlags)
    )}
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: description: "# @option --${name} ${description}") options
    )}
    # @arg args~ Arguments for ${agent}
    declare ${lib.concatStringsSep " " variables}
    argc_args=()
    # Only the wrapper options at the front are for argc. The scan inserts
    # the `--` itself, so agent arguments need no separator.
    wrapper_args=()
    sandbox_args=()
    while [ $# -gt 0 ]; do
      case "$1" in
        ${lib.concatMapStringsSep " | " (name: "--${name}") (lib.attrNames sandboxFlags)})
          sandbox_args+=("$1")
          wrapper_args+=("$1")
          ;;
        ${lib.concatMapStringsSep " | " (name: "--${name}") optionNames})
          if [ $# -lt 2 ]; then
            echo "${agent}-yolo: $1 requires a value" >&2
            exit 1
          fi
          sandbox_args+=("$1" "$2")
          wrapper_args+=("$1" "$2")
          shift
          ;;
        ${lib.concatMapStringsSep " | " (name: "--${name}=*") optionNames})
          sandbox_args+=("$1")
          wrapper_args+=("$1")
          ;;
        ${
          lib.concatMapStringsSep " | " (name: "--${name}") names
        } | -h | --help) wrapper_args+=("$1") ;;
        --) shift; break ;;
        *) break ;;
      esac
      shift
    done
    eval "$(argc --argc-eval "$0" "''${wrapper_args[@]}" -- "$@")"
    set -- "''${argc_args[@]}"

    sandbox=()
    if [ "''${#sandbox_args[@]}" -gt 0 ] && ${
      if sandboxed then ''[ "''${argc_no_sandbox:-0}" -eq 1 ]'' else "true"
    }; then
      echo "${agent}-yolo: sandbox options require the agent sandbox to be enabled" >&2
      exit 1
    fi
    if [ "''${argc_no_sandbox:-0}" -eq 1 ]; then
      echo "${agent}-yolo: ${
        if sandboxed then
          "WARNING: running on the host, outside the sandbox"
        else
          "there is no agent sandbox on this host"
      }" >&2
    ${lib.optionalString sandboxed ''
      else
        sandbox=(${lib.getExe config.programs.agent-sandbox.package} "''${sandbox_args[@]}")
        if [ -z "''${argc_profile+x}" ]; then
          sandbox+=(--profile ${agent})
        fi
        sandbox+=(--)
    ''}fi
    ${text}
  '';
}
