# Keep wrapper flags before client arguments. A session receives the mode
# (host or sandbox) and the original client arguments.
{
  pkgs,
  sandboxPackage,
  agent,
  client ? null,
  describe,
  sandbox,
  launchPrefix ? null,
  flags ? { },
  runtimeInputs ? [ ],
  session ? null,
  command ? agent,
  hostUpdate ? [ ],
  preferLocal ? false,
  update ? null,
  updateArgs ? { },
}:
let
  inherit (pkgs) lib;
  sandboxed = sandbox && pkgs.stdenv.hostPlatform.isLinux;
  pin = (lib.importJSON ../../flake.lock).nodes.nixpkgs-unstable.locked;
  # Evaluate release metadata only on an explicit update.
  updater = pkgs.writeText "update-${agent}.nix" ''
    let
      release = import ${./yolo/release.nix} "github:NixOS/nixpkgs/${pin.rev}?narHash=${pin.narHash}";
    in
    import ${update} (release // ${lib.generators.toPretty { } updateArgs})
  '';
  clients = (sandboxPackage.clients or { }) // {
    ${agent} = client;
  };
  clientScript = ''
    nix=${pkgs.nix}/bin/nix
    updater=${updater}
    select_profile() {
      case "$1" in
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (
            name: package:
            "${name}) select_client ${
              lib.escapeShellArgs [
                name
                (lib.getName package)
                (lib.getVersion package)
              ]
            } ;;"
          ) clients
        )}
      esac
    }
  ''
  + builtins.readFile ./yolo/client.sh;
  sessionDir = pkgs.linkFarm "${agent}-session" (
    {
      "__main__.py" = session.main;
      "yolo_session.py" = ./yolo-session.py;
    }
    // (session.files or { })
  );
  flagArgs = names: lib.escapeShellArgs (map (name: "--${name}") names);
  prefixFlags = if launchPrefix == null then { } else launchPrefix.flags;
  allFlags = flags // {
    no-sandbox = "Run on the host, outside the agent sandbox";
  };
  cli = (import ./agent-sandbox/options.nix { inherit lib pkgs; }).cli agent;
  optionNames = map (name: lib.removeSuffix "*" name) (lib.attrNames cli.options);
  names = lib.attrNames allFlags;
  baseFlags = names ++ lib.attrNames cli.flags;
  reserved =
    baseFlags
    ++ optionNames
    ++ [
      "help"
      "version"
    ];
  variables = map (name: "argc_" + lib.replaceStrings [ "-" ] [ "_" ] name) names;
in
assert sandboxed && client != null -> update != null;
assert lib.all (
  name: builtins.match "[a-z][a-z0-9-]*" name != null && !(builtins.elem name reserved)
) (lib.attrNames prefixFlags);
pkgs.writeArgcApplication {
  name = "${agent}-yolo";
  inherit runtimeInputs;
  passthru = {
    inherit client;
    wrapperFlags = baseFlags ++ lib.attrNames prefixFlags;
    wrapperOptions = optionNames;
  };
  text = ''
    # @describe ${describe}
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: description: "# @flag --${name} ${description}") (allFlags // prefixFlags)
    )}
    ${cli.annotations}
    # @arg args~ Arguments for ${agent}
    declare ${lib.concatStringsSep " " variables}
    agent=${lib.escapeShellArg agent}
    launch=(${lib.optionalString (launchPrefix != null) (lib.escapeShellArgs launchPrefix.command)})
    prefix_flags=(${flagArgs (lib.attrNames prefixFlags)})
    wrapper_flags=(${flagArgs names})
    sandbox_flags=(${flagArgs (lib.attrNames cli.flags)})
    sandbox_options=(${flagArgs optionNames})
  ''
  + builtins.readFile ./yolo/arguments.sh
  + lib.optionalString (sandboxed && client != null) clientScript
  + ''
    sandbox_exe=${lib.optionalString sandboxed (lib.getExe sandboxPackage)}
    pinned_bin=${lib.optionalString (client != null) "${lib.getBin client}/bin"}
    coreutils=${pkgs.coreutils}/bin
    prefer_local=${if preferLocal then "1" else "0"}
    host_update=(${lib.escapeShellArgs hostUpdate})
    command=(${lib.escapeShellArg command})
    session=(${
      lib.optionalString (session != null) ''
        ${lib.getExe session.python} -I ${sessionDir} ${session.args or ""}
      ''
    })
  ''
  + builtins.readFile ./yolo/launch.sh;
}
