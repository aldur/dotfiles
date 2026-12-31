# A session receives its flags, the mode (host or sandbox) and the client arguments.
{
  pkgs,
  sandboxPackage,
  agent,
  client ? null,
  describe,
  sandbox,
  launchPrefix ? null,
  session ? { },
  prepare ? { },
  command ? agent,
  hostCommand ? command,
  update ? null,
}:
let
  inherit (pkgs) lib;
  sandboxed = sandbox && pkgs.stdenv.hostPlatform.isLinux;
  pin = (lib.importJSON ../../../flake.lock).nodes.nixpkgs-unstable.locked;
  updater = pkgs.writeText "update-${agent}.nix" ''
    import ${update} (import ${./release.nix} {
      source = "github:NixOS/nixpkgs/${pin.rev}?narHash=${pin.narHash}";
    })
  '';
  clients = (sandboxPackage.clients or { }) // {
    ${agent} = client;
  };
  cli = (import ../agent-sandbox/options.nix { inherit lib pkgs; }).cli agent;
  optionNames = map (lib.removeSuffix "*") (lib.attrNames cli.options);
  prefixFlags = if launchPrefix == null then { } else launchPrefix.flags;
  sessionFlags = session.flags or { };
  prepareOptions = prepare.options or { };
  prepareOptionNames = map (lib.removeSuffix "*") (lib.attrNames prepareOptions);
  flags = sessionFlags // {
    no-sandbox = "Run on the host, outside the agent sandbox";
  };
  baseFlags = lib.attrNames flags ++ lib.attrNames cli.flags;
  reserved = [
    "no-sandbox"
  ]
  ++ lib.attrNames cli.flags
  ++ optionNames
  ++ [
    "help"
    "version"
  ];
in
assert sandboxed && client != null -> update != null;
assert lib.all (
  name: builtins.match "[a-z][a-z0-9-]*" name != null && !(builtins.elem name reserved)
) (lib.attrNames (sessionFlags // prefixFlags) ++ prepareOptionNames);
assert builtins.intersectAttrs sessionFlags prefixFlags == { };
pkgs.writeArgcApplication {
  name = "${agent}-yolo";
  passthru = {
    inherit client;
    wrapperFlags = baseFlags ++ lib.attrNames prefixFlags;
    wrapperOptions = optionNames ++ prepareOptionNames;
  };
  text = ''
    # @describe ${describe}
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: description: "# @flag --${name} ${description}") (flags // prefixFlags)
    )}
    ${cli.annotations}
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: description: "# @option --${name} ${description}") prepareOptions
    )}
    # @arg args~ Arguments for ${agent}
    ${lib.toShellVars {
      inherit agent;
      command = if sandboxed then command else hostCommand;
      host_command = hostCommand;
      launch = if launchPrefix == null then [ ] else launchPrefix.command;
      routes =
        lib.genAttrs optionNames (_: "option")
        // lib.genAttrs prepareOptionNames (_: "prepare")
        // lib.mapAttrs (_: _: "sandbox") cli.flags
        // lib.mapAttrs (_: _: "prefix") prefixFlags
        // lib.mapAttrs (_: _: "session") sessionFlags
        // {
          no-sandbox = "host";
        };
      sandbox_exe = lib.optionalString sandboxed (lib.getExe sandboxPackage);
      pinned_bin = lib.optionalString (client != null) "${lib.getBin client}/bin";
      coreutils = "${pkgs.coreutils}/bin";
      session = session.command or [ ];
      prepare = prepare.command or [ ];
    }}
  ''
  + lib.optionalString (sandboxed && client != null) (
    lib.toShellVars {
      nix = "${pkgs.nix}/bin/nix";
      updater = toString updater;
      packages = lib.mapAttrs (_: lib.getName) clients;
      versions = lib.mapAttrs (_: lib.getVersion) clients;
    }
    + "\n"
    + builtins.readFile ./client.sh
  )
  + builtins.readFile ./launch.sh;
}
