{
  lib,
  pkgs,
  runCommand,
  base,
  flakeLaunchers,
}:
let
  testPython = pkgs.python3.withPackages (ps: [ ps.pyte ]);
  homeFor = evaluated: evaluated.config.home-manager.users.${evaluated.config.mainUser};
  evaluate =
    extra:
    homeFor (
      base.extendModules {
        modules = [
          extra
          {
            # The cases change agent options only.
            _module.args.pkgs = lib.mkForce base.pkgs;
            _module.args.pkgsUnstable = lib.mkForce base._module.args.pkgsUnstable;
          }
        ];
      }
    );

  cases = {
    empty = { };
    codex.codex = true;
    claude.claude = true;
    all = {
      codex = true;
      claude = true;
      pi = true;
    };
    unsandboxed = {
      codex = true;
      claude = true;
      sandbox = false;
    };
    services = {
      codex = true;
      claude = true;
      docker = true;
      journal = true;
    };
  };

  homes = lib.mapAttrs (
    _: case:
    let
      agent = name: {
        enable = case.${name} or false;
        sandbox = {
          enable = case.sandbox or true;
          allowDocker = case.docker or false;
          allowJournal = case.journal or false;
          network = "host";
          allowedHosts = lib.optional (name == "codex") "custom.test";
        };
      };
    in
    evaluate {
      home-manager.users.${base.config.mainUser}.programs.pi = agent "pi";
      programs.aldur = {
        codex = agent "codex";
        claude-code = agent "claude";
      };
    }
  ) cases;
  defaults = homeFor base;
  all = homes.all.programs.agent-sandbox;

  check =
    name: case:
    let
      home = homes.${name};
      sandbox = home.programs.agent-sandbox;
      installCount = package: lib.count (p: toString p == toString package) home.home.packages;
    in
    installCount sandbox.package == (if name == "empty" then 0 else 1)
    && lib.all (launcher: installCount launcher == 1) (lib.attrValues sandbox.launchers)
    &&
      lib.all
        (
          agent:
          (sandbox.launchers ? ${agent}) == (case.${agent} or false)
          && !(home.home.shellAliases ? "${agent}-yolo")
        )
        [
          "codex"
          "claude"
          "pi"
        ];

  # Execute the actual module-generated launchers. The probe agent records
  # their observable contract; the separate CLI check uses the pinned clients.
  manifest =
    mode:
    pkgs.writeText "agent-yolo-${mode}-cases.json" (
      builtins.toJSON {
        flakeLaunchers = lib.optionalAttrs (mode == "lifecycle") (lib.mapAttrs (_: lib.getExe) flakeLaunchers);
        cases = lib.mapAttrs (name: case: {
          sandbox = case.sandbox or true;
          docker = case.docker or false;
          journal = case.journal or false;
          launchers = lib.mapAttrs (_: lib.getExe) homes.${name}.programs.agent-sandbox.launchers;
        }) cases;
        sandbox = lib.getExe all.package;
        nix = "${pkgs.nix}/bin/nix";
        updates =
          lib.mapAttrs
            (
              agent: name:
              runCommand "${name}-999.0.0" { } ''
                mkdir -p "$out/bin"
                cat > "$out/bin/${agent}" <<'SCRIPT'
                #!${pkgs.bash}/bin/bash
                test ! -e "$HOME/host-only" || exit 78
                echo updated-${agent}
                SCRIPT
                chmod +x "$out/bin/${agent}"
              ''
            )
            {
              codex = "codex";
              claude = "claude-code";
              pi = "pi-coding-agent";
            };
        withoutPi = lib.getExe defaults.programs.agent-sandbox.package;
        managed = {
          codex = homes.all.programs.aldur.codex.managedHome;
          claude = homes.all.programs.aldur.claude-code.managedHome;
          pi = homes.all.programs.pi.managedHome;
        };
        probe = "${./yolo-probe.py}";
        instructions = ../../agents/AGENTS.md;
        native = {
          codex = lib.getExe all.launchers.codex.client;
          claude = lib.getExe all.launchers.claude.client;
          pi = lib.getExe all.launchers.pi.client;
        };
        bash = "${pkgs.bash}/bin/bash";
        python = "${testPython}/bin/python3";
        bwrap = lib.getExe pkgs.bubblewrap;
        dbus = "${pkgs.dbus}/bin/dbus-run-session";
        dbusConfig = "${pkgs.dbus}/share/dbus-1/session.conf";
        certificates = "${pkgs.cacert}/etc/ssl/certs";
        path = lib.makeBinPath [
          pkgs.bash
          pkgs.coreutils
          pkgs.git
          pkgs.dbus
        ];
      }
    );
  runTests = mode: ''
    ${testPython}/bin/python3 ${./yolo-e2e.py} ${manifest mode} ${mode}
    touch "$out"
  '';

in
assert defaults.programs.aldur.codex.sandbox.network == "internet";
assert defaults.programs.aldur.claude-code.sandbox.network == "internet";
assert defaults.programs.aldur.codex.sandbox.allowedHosts == null;
assert !defaults.programs.aldur.codex.sandbox.allowJournal;
assert !defaults.programs.aldur.claude-code.sandbox.allowJournal;
assert lib.assertMsg (lib.all lib.id (
  lib.mapAttrsToList check cases
)) "agent-sandbox package or -yolo script integration failed";
runCommand "agent-sandbox-modules" {
  passthru.codexSandbox = homes.codex.programs.agent-sandbox.package;
  passthru.transportManifest = manifest "wrappers";
  passthru.tests.lifecycle = runCommand "agent-yolo-lifecycle" { } (runTests "lifecycle");
  passthru.tests.cli = runCommand "agent-yolo-cli" { } (runTests "cli");
} ''
  (
    ${lib.toShellVars (lib.filterAttrs (name: _: lib.hasPrefix "GIT_CONFIG_" name) defaults.home.sessionVariables)}
    export GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1
    git=${lib.getExe pkgs.git}
    "$git" init -q nested
    cd nested
    "$git" config --local core.fsmonitor true
    "$git" config --local core.hooksPath .hooks
    test "$("$git" config --get core.fsmonitor)" = false
    test "$("$git" config --get core.hooksPath)" = /dev/null
    "$git" status --porcelain
  )
  test -d ${pkgs.playwright-lazy.browser}
  ${runTests "wrappers"}
''
