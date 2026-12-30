{
  pkgs,
  pkgsUnstable,
  # This flake and its inputs, for the pins it discovers and the system the
  # headless check evaluates.
  self,
  inputs,
  # The package sets the repo-wide checks walk. Bound by flake.nix rather than
  # read back off `self`, which would make the checks depend on their own flake.
  packages,
  overlayPackages,
}:

# The flake's `checks` output.
#
# Checks about the repo as a whole live in this directory. Tests of one
# specific thing stay next to what they test — a package's `passthru.tests`, a
# module's `tests/` — and are only wired up from here, so they are also
# reachable the way that thing is used (`nix-update --test`, for one).

let
  inherit (pkgs.stdenv.hostPlatform) system;
  vmTest =
    file:
    let
      test = pkgs.callPackage file { };
    in
    if system == "x86_64-linux" && test.config.requiredFeatures.kvm then
      test.extend {
        modules = [
          {
            defaults.virtualisation.memorySize = pkgs.lib.mkDefault 512;
            # The ACPI clock traps into QEMU on each time read.
            defaults.boot.kernelParams = pkgs.lib.mkAfter [ "clocksource=kvm-clock" ];
          }
        ];
      }
    else
      test;
  darwinPackages = pkgs.callPackage ./darwin-overlays.nix { inherit inputs; };
  defaults = pkgs.callPackage ./headless-defaults.nix {
    inherit self inputs system;
  };
  agentSandboxModules = pkgs.callPackage ../modules/home/agent-sandbox/tests/modules.nix {
    base = defaults.headless;
    flakeLaunchers = {
      codex = self.legacyPackages.${system}.codex-yolo;
      claude = self.legacyPackages.${system}.claude-yolo;
      pi = packages.pi-yolo;
    };
  };
in

{
  # Fails if a package pins a source without saying how to bump it.
  pinned-packages = pkgs.callPackage ./pinned-packages.nix {
    discovered = self.legacyPackages.${system}.discoveredPins;
  };

  # Fails if nixpkgs has caught up with a package this repo only carries
  # because nixpkgs lacked it.
  nixpkgs-absence = pkgs.callPackage ./nixpkgs-absence.nix {
    candidates = packages // overlayPackages;
    # `legacyPackages` rather than a fresh `import`: the same memoized,
    # un-overlaid package set the rest of this flake reuses.
    upstream = inputs.nixpkgs.legacyPackages.${system};
  };

  # Carried as `passthru.tests` on the packages, so `nix-update --test` runs
  # them on a bump too.
  gpg-encrypt = pkgs.gpg-encrypt.tests.integration;
  git-verify-ssh = pkgs.git-verify-ssh.tests.integration;
  markdownlint-formatting = pkgs.markdownlint-cli2.tests.formatting;
  update-pins-cooldown = pkgs.update-pins.tests.cooldown;
  taskmd-ui = pkgs.taskmd-ui.tests.smoke;
  solidity-language-server = pkgs.nomicfoundation-solidity-language-server.tests.smoke;
  agent-log = pkgs.agent-log.tests.integration;
  pi-completions = import ../packages/pi/tests/completions.nix {
    inherit pkgs;
    inherit (packages) pi pi-yolo;
  };
  pi-config-sync = pkgs.pi.configSync.tests.integration;
  pi-extensions = import ../packages/pi/tests/extensions { inherit pkgs; };
  pi-standalone = import ../packages/pi/tests/standalone.nix {
    inherit pkgs;
    inherit (packages) pi pi-yolo;
  };
  qemu-vm-preflight = self.legacyPackages.${system}.qemu-vm.tests.preflight;

  llm-runtime = pkgs.callPackage ./llm-runtime.nix { };

  # The editor's light/full split stays split: both start headless, the heavy
  # language tooling stays in full and out of light.
  lazyvim-variants = pkgs.callPackage ./lazyvim-variants.nix {
    inherit (packages) lazyvim lazyvim-light;
  };

  # The tmux popup wrapper: the per-window session, and the FILE reload on
  # reattach, which must land in normal mode whatever mode the popup died in.
  lazyvim-popup = pkgs.callPackage ./lazyvim-popup.nix {
    inherit (packages) lazyvim-light;
  };

  # The lazygit counterpart: `q` backgrounds the per-window session, `Q` ends it.
  lazygit-popup = pkgs.callPackage ./lazygit-popup.nix { };
  tmux-palette = pkgs.callPackage ./tmux-palette.nix { };

  passage-yubikey = import ../modules/home/tests/secrets.nix { inherit pkgs; };

  gh-token = import ../packages/gh-token/test.nix { inherit pkgs; };

  # The build runs config-loading and hot-reload regression tests.
  lazygit-config = pkgs.lazygit;
  claude-state = pkgs.callPackage ../modules/home/claude/tests/claude-state.nix {
    inherit self inputs;
  };
}
// pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
  # macOS rejects fish at startup if a store path rewrite damages its signature.
  fish = pkgs.testers.testVersion { package = pkgs.fish; };
}
// pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
  faraday = pkgs.faraday.tests.integration;
  # Exercise the same unstable Codex runtime installed by the home module.
  codex-runtime = pkgs.linkFarm "codex-runtime-tests" {
    inherit (pkgsUnstable.codex.tests) voice-runtime app-server-daemon;
  };
  slim-runtime = pkgs.callPackage ./slim-runtime.nix { };
  playwright-runtime = pkgs.callPackage ./playwright-runtime.nix { };
  playwright-lazy = import ./playwright-lazy.nix { inherit pkgs; };
  pi-browser = import ../packages/pi/tests/browser {
    inherit pkgs;
    inherit (packages) pi;
  };
  runtime-libraries = pkgs.callPackage ./runtime-libraries.nix { };
  container-size-guard = pkgs.callPackage ./container-image/tests.nix { };
  home-portability = import ./home-portability.nix {
    inherit
      self
      inputs
      pkgs
      darwinPackages
      ;
  };

  go-telemetry =
    let
      home = self.legacyPackages.${system}.homeConfiguration.config;
    in
    assert !home.programs.go.enable;
    pkgs.runCommand "go-telemetry" { } ''
      export HOME="$TMPDIR/home"
      export XDG_CONFIG_HOME="$HOME/.config"
      mkdir -p "$XDG_CONFIG_HOME/go/telemetry"
      ln -s ${home.xdg.configFile."go/telemetry/mode".source} "$XDG_CONFIG_HOME/go/telemetry/mode"
      test "$(${pkgs.go}/bin/go env GOTELEMETRY)" = off
      ${pkgs.gopls}/bin/gopls version
      test ! -e "$XDG_CONFIG_HOME/go/telemetry/local"
      test ! -e "$XDG_CONFIG_HOME/go/telemetry/upload"
      ${pkgs.go}/bin/go env -w GOPROXY=direct
      test "$(${pkgs.go}/bin/go env GOPROXY)" = direct
      touch "$out"
    '';

  crostini-ssh = vmTest ../base_hosts/crostini/tests/ssh.nix;
  crostini-piv = vmTest ../base_hosts/crostini/tests/piv.nix;
  avf-agent = vmTest ../base_hosts/avf/tests/agent.nix;
  avf-display = vmTest ../base_hosts/avf/tests/display.nix;
  avf-smartcard = vmTest ../base_hosts/avf/tests/smartcard.nix;
  network-hardening = vmTest ../modules/nixos/tests/network-hardening.nix;
  read-only-home = import ../modules/nixos/tests/read-only-home.nix { inherit self inputs pkgs; };

  codex-settings = pkgs.callPackage ../modules/home/codex/tests/codex-settings.nix {
    inherit self inputs system;
  };
  agent-instructions = pkgs.callPackage ../modules/home/agents/tests { inherit self; };
  pi-home-skills = import ../packages/pi/tests/home-skills.nix {
    inherit pkgs self inputs;
    inherit (packages) pi;
  };

  agent-sandbox = pkgs.callPackage ../modules/home/agent-sandbox/tests { };
  agent-sandbox-network = pkgs.callPackage ../modules/home/agent-sandbox/tests/network.nix {
    inherit (agentSandboxModules) codexSandbox;
  };
  pi-model-relay = pkgs.callPackage ../base_hosts/pi-container/tests/relay.nix { };
  agent-sandbox-transport = pkgs.callPackage ../modules/home/agent-sandbox/tests/transport.nix {
    manifest = agentSandboxModules.transportManifest;
  };
  agent-sandbox-modules = agentSandboxModules;
  agent-yolo-updates = pkgs.callPackage ../modules/home/agent-launcher/tests/updates.nix { };
  agent-yolo-launcher = pkgs.callPackage ../modules/home/agent-launcher/tests { };
  agent-yolo-sessions = pkgs.callPackage ../modules/home/agent-launcher/tests/sessions.nix { };
  agent-yolo-cli = agentSandboxModules.tests.cli;
  agent-yolo-lifecycle = agentSandboxModules.tests.lifecycle;

  # Budgets and forbidden-path guards for every derivation the flake
  # exports, discovered rather than enumerated so nothing is forgotten
  # (see overlays/slim.nix for why silent regressions are the risk).
  # Linux-only, like the repacks the budgets were measured against:
  # darwin hands back the stock packages, so there is no slimming to
  # guard — weighing those closures would only spend the macOS runner
  # building every package to judge it by someone else's numbers.
  slim-closures =
    let
      # Same trick as `overlayPackages` in flake.nix: the overlay's own
      # attr names, resolved through the final `pkgs`.
      slimPackages = builtins.intersectAttrs (import ../overlays/slim.nix { inherit self; } pkgs pkgs) pkgs;
      candidates = slimPackages // overlayPackages // packages // { inherit (pkgs) comma nix-direnv; };
    in
    pkgs.callPackage ./slim-closures.nix {
      knownNames = builtins.attrNames candidates;
      packagesUnderGuard = pkgs.lib.filterAttrs (
        _: v:
        # tryEval: packages for other platforms throw when forced — some
        # only once instantiation reaches a platform-gated dependency
        # (c920-defaults wraps darwin's uvc-util), hence the drvPath probe.
        (builtins.tryEval (
          pkgs.lib.isDerivation v && pkgs.lib.meta.availableOn pkgs.stdenv.hostPlatform v && v.drvPath != null
        )).value or false
      ) candidates;
    };

  # agent-log is installed when any agent is, and only then.
  agent-log-gating = pkgs.callPackage ./agent-log-gating.nix {
    inherit self system;
  };

  headless-defaults = defaults.check;
}
// pkgs.lib.optionalAttrs (system == "x86_64-linux") {
  # One runner is sufficient for these platform-independent checks.
  override-until-upgrade =
    assert import ../utils/tests/override-until-upgrade.nix;
    pkgs.runCommand "override-until-upgrade-test" { } ''
      touch "$out"
    '';

  # Evaluate the Darwin overlays for stable and unstable packages.
  darwin-overlays = darwinPackages.check;

  merge-container-config =
    pkgs.callPackage ../modules/darwin/tests/merge-container-config-test.nix
      { };
}
