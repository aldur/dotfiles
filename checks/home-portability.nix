# Force the activation derivations: checking a few option values alone misses
# undefined module arguments and package failures in disabled/default branches.
{
  self,
  inputs,
  pkgs,
  darwinPackages,
}:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;
  standalone = self.legacyPackages.${system}.homeConfiguration;
  minimal = self.lib.mkHome {
    inherit system;
    profile = "minimal";
    # The standalone Linux defaults require modules that minimal omits.
    modules = [
      {
        disabledModules = [ ../base_hosts/home-manager/linux.nix ];
        imports = [ ../modules/nixpkgs.nix ];
      }
    ];
  };
  custom = self.lib.mkHome {
    inherit system;
    profile = "headless";
    username = "alice";
    homeDirectory = "/srv/alice";
    modules = [
      {
        identity.githubUser = "alice";
        identity.authorizedKeys = [ "standalone-key" ];
        programs.aldur = {
          lazyvim.enable = false;
          claude-code.enable = true;
          codex.enable = true;
        };
        programs.better-nix-search.enable = true;
      }
    ];
  };
  base = inputs.nixpkgs.lib.nixosSystem {
    inherit system;
    specialArgs = {
      inherit inputs;
      profile = "headless";
    };
    modules = [
      self.nixosModules.default
      self.nixosModules.preservation-user
      {
        mainUser = "alice";
        extraUsers = [ "bob" ];
        users.users.bob = {
          isNormalUser = true;
          home = "/home/bob";
        };
        identity = {
          githubUser = "alice";
          email = "alice@example.org";
          authorizedKeys = [
            "first-system-key"
            "second-system-key"
          ];
        };
        programs.aldur = {
          codex.enable = true;
        };
        home-manager.users.bob = {
          programs.aldur.codex.enable = false;
          programs.aldur.claude-code.enable = true;
          identity.authorizedKeys = [ "bob-only-key" ];
        };
      }
    ];
  };
  nixos = base.extendModules {
    modules = [ { home-manager.users.alice.programs.aldur.lazyvim.enable = true; } ];
  };
  alice = nixos.config.home-manager.users.alice;
  bob = nixos.config.home-manager.users.bob;
  aliceEditor = alice.programs.aldur.lazyvim.out.packages.lazyvim;
  lazyvimLight = self.packages.${system}.lazyvim-light;
  # These guests use the same overlays and package settings.
  guest =
    module:
    base.extendModules {
      modules = [
        module
        {
          _module.args.pkgs = lib.mkForce nixos.pkgs;
          _module.args.pkgsUnstable = lib.mkForce nixos._module.args.pkgsUnstable;
        }
      ];
    };
  qemu = guest ../base_hosts/qemu/qemu.nix;
  apple = guest ../base_hosts/apple-container/configuration.nix;

  # Evaluate the actual Darwin home module and bridge with a small system
  # fixture. This uses the Darwin overlays but needs neither a Mac builder nor
  # the host-only Homebrew/Rosetta inputs of the macOS template.
  darwinSystem = nixos.config // {
    programs = nixos.config.programs // {
      aldur = nixos.config.programs.aldur // {
        codex = nixos.config.programs.aldur.codex // {
          enable = false;
        };
        claude-code = nixos.config.programs.aldur.claude-code // {
          preferLocalInstallation = false;
        };
      };
    };
  };
  darwin = inputs.home-manager.lib.homeManagerConfiguration {
    pkgs = darwinPackages.pkgsDarwin;
    extraSpecialArgs = {
      inherit inputs;
      profile = "headless";
      stateVersion = "25.05";
      inherit (darwinPackages) pkgsUnstable;
      osConfig = darwinSystem;
    };
    modules = [ ../modules/darwin/home.nix ];
  };
  declarations =
    (import ../modules/shared/options.nix {
      config = nixos.config;
      inherit pkgs lib;
    }).options;
  sharedPaths = lib.collect builtins.isList (
    lib.mapAttrsRecursiveCond (value: !lib.isOption value) (path: _: path) declarations
  );
  comparable = value: if lib.isDerivation value then value.drvPath else value;
  drift =
    source: home:
    lib.filter (
      path: comparable (lib.getAttrFromPath path source) != comparable (lib.getAttrFromPath path home)
    ) sharedPaths;
  nixosDrift = drift nixos.config alice;
  darwinDrift = drift darwinSystem darwin.config;
  hasPackage = name: home: lib.any (p: lib.getName p == name) home.home.packages;
  checkFullTools = expected: home:
    let
      tmux = home.programs.tmux.extraConfig;
    in
    home.programs.lazygit.enable == expected
    && home.programs.direnv.enable == expected
    && lib.all (name: hasPackage name home == expected) [
      "age"
      "rig"
      "totp-cli"
      "moreutils"
      "lazygit-popup"
      "lazyvim-popup"
      "taskmd-ui"
      "taskmd-ui-popup"
      "tmux-palette"
      "tmux-popup-session"
    ]
    && lib.all (name: lib.hasInfix name tmux == expected) [
      "lazygit"
      "lazyvim-popup"
      "taskmd-ui-popup"
      "tmux-palette"
      "tmux-popup-session"
      "window-unlinked"
      "_taskmd_"
    ];
  require = message: condition: lib.assertMsg condition "home portability: ${message}";
in
assert require (
  "shared options drifted: "
  + lib.concatMapStringsSep ", " (lib.concatStringsSep ".") (nixosDrift ++ darwinDrift)
) (nixosDrift == [ ] && darwinDrift == [ ]);
assert require "home-only tools and aliases" (
  hasPackage "totp-cli" alice
  && hasPackage "totp-cli" standalone.config
  && !(lib.any (p: lib.getName p == "totp-cli") nixos.config.environment.systemPackages)
  &&
    lib.all
      (
        name:
        !(builtins.hasAttr name nixos.config.environment.shellAliases)
        && alice.home.shellAliases.${name} == standalone.config.home.shellAliases.${name}
        && darwin.config.home.shellAliases.${name} == standalone.config.home.shellAliases.${name}
      )
      [
        "gst"
        "gp"
        "gc"
        "ta"
        "tls"
      ]
);
assert require "developer tools stay in the user environment" (
  lib.all
    (
      package:
      lib.any (p: p.outPath == package.outPath) standalone.config.home.packages
      && !(lib.any (p: p.outPath == package.outPath) nixos.config.environment.systemPackages)
    )
    (
      with pkgs;
      [
        age
        universal-ctags
        watch
        ripgrep-all
        tree
        rig
        difftastic
      ]
    )
  && lib.all (name: hasPackage name alice) [
    "age"
    "tree"
    "rig"
  ]
);
assert require "authorized keys retain their order and per-user overrides remain possible" (
  alice.identity.authorizedKeys == [
    "first-system-key"
    "second-system-key"
  ]
  && bob.identity.authorizedKeys == [ "bob-only-key" ]
);
assert require "native app and build use the same configuration" (
  self.apps.${system}.home.program == "${standalone.activationPackage}/activate"
  && self.legacyPackages.${system}.home.drvPath == standalone.activationPackage.drvPath
  && self.apps.${system} ? validate-claude-settings
);
assert require "standalone defaults" (
  standalone.config.home.username == "aldur"
  && standalone.config.home.homeDirectory == "/home/aldur"
  && standalone.config.programs.git.settings.user.name == "aldur"
  && standalone.config.programs.git.settings.user.email == "aldur@users.noreply.github.com"
  && standalone.config.targets.genericLinux.enable
  && standalone.config.programs.aldur.profile == "workstation"
);
assert require "personal tools and tmux popups require a full profile" (
  checkFullTools false minimal.config
  && checkFullTools true custom.config
  && checkFullTools true standalone.config
);
assert require "minimal omits desktop and manual support" (
  minimal.config.programs.fish.package == minimal.pkgs.fish-minimal
  && !minimal.config.xdg.mime.enable
  && !minimal.config.manual.manpages.enable
  && !minimal.config.programs.man.enable
  && !minimal.config.fonts.fontconfig.enable
);
assert require "llm defaults" (
  lib.all (home: !home.programs.llm.enable) [
    standalone.config
    custom.config
    alice
    bob
    darwin.config
    qemu.config.home-manager.users.alice
    apple.config.home-manager.users.alice
  ]
);
assert require "Go telemetry does not enable Go or manage its environment" (
  lib.all (home:
    !home.programs.go.enable
    && home.programs.go.telemetry.mode == "off"
    && !(home.xdg.configFile ? "go/env")
    && !(home.home.file ? "Library/Application Support/go/env")
  ) [ standalone.config custom.config alice bob darwin.config ]
);
assert require "Go telemetry uses only the native platform path" (
  lib.all (home:
    home.xdg.configFile."go/telemetry/mode".text == "off 1970-01-01"
    && !(home.home.file ? "Library/Application Support/go/telemetry/mode")
  ) [ standalone.config custom.config alice bob ]
  && darwin.config.home.file."Library/Application Support/go/telemetry/mode".text == "off 1970-01-01"
  && !(darwin.config.xdg.configFile ? "go/telemetry/mode")
);
assert require "standalone customization and agent packages" (
  custom.config.home.username == "alice"
  && custom.config.home.homeDirectory == "/srv/alice"
  && custom.config.programs.git.settings.user.email == "alice@users.noreply.github.com"
  && custom.config.home.sessionVariables.EDITOR == "nvim"
  && !custom.config.programs.atuin.enable
  && !custom.config.programs.difftastic.enable
  && !(custom.config.home.shellAliases ? gd)
  && hasPackage "codex" custom.config
  && hasPackage "claude-code" custom.config
);
assert require "Claude's unfree allowance stays local to its home module" (
  !(builtins.elem "claude-code" custom.config.nixpkgs.allowUnfreeByName)
  && !(builtins.elem "claude-code" nixos.config.nixpkgs.allowUnfreeByName)
  && !nixos.config.programs.aldur.claude-code.enable
  && hasPackage "claude-code" bob
);
assert require "NixOS settings and per-user overrides" (
  alice.home.username == "alice"
  && bob.home.username == "bob"
  && alice.home.stateVersion == nixos.config.system.stateVersion
  && alice.programs.git.settings.user.email == "alice@example.org"
  && hasPackage "codex" alice
  && !hasPackage "codex" bob
  && !alice.programs.atuin.enable
);
assert require "no system LazyVim module" (!(nixos.options.programs.aldur ? lazyvim));
assert require "no editor bridge" (!(nixos.options.programs.aldur ? editorPackage));
assert require "no system LazyVim package" (
  !(lib.any (p: p.outPath == aliceEditor.outPath) nixos.config.environment.systemPackages)
);
assert require "bare system editor" (
  lib.any (p: p.outPath == nixos.pkgs.neovim-bare.outPath) nixos.config.environment.systemPackages
);
assert require "Alice has LazyVim" (
  lib.any (p: p.outPath == aliceEditor.outPath) alice.home.packages
  && alice.home.shellAliases.lv == aliceEditor.meta.mainProgram
);
assert require "lv runs the light variant" (
  (custom.extendModules {
    modules = [ { home.packages = [ lazyvimLight ]; } ];
    specialArgs = { inherit (custom._module.args) pkgs pkgsUnstable; };
  })
  .config.home.shellAliases.lv == lazyvimLight.meta.mainProgram
);
assert require "Bob has no LazyVim" (
  !bob.programs.aldur.lazyvim.enable
  && !(lib.any (p: p.outPath == aliceEditor.outPath) bob.home.packages)
  && !(bob.home.shellAliases ? lv)
);
assert require "Alice persists LazyVim" nixos.config.aldur.preservation-user.persistLazyvim;
assert require "Bob does not persist LazyVim" (
  !(nixos.extendModules {
    modules = [ { aldur.preservation-user.username = "bob"; } ];
  }).config.aldur.preservation-user.persistLazyvim
);
assert require "host settings follow mainUser" (
  lib.all
    (
      host:
      let
        c = host.config;
        home = c.home-manager.users.alice;
      in
      !(c.home-manager.users ? aldur)
      && !(c.users.users ? aldur)
      && hasPackage "nix-search" home
      && lib.any (p: p.outPath == aliceEditor.outPath) home.home.packages
      && c.users.users.alice.openssh.authorizedKeys.keys == c.identity.authorizedKeys
    )
    [
      qemu
      apple
    ]
  && qemu.config.services.getty.autologinUser == "alice"
  && apple.config.virtualisation.appleContainer.username == "alice"
);
assert require "Darwin settings" (
  darwin.config.home.homeDirectory == "/Users/alice"
  && darwin.config.home.stateVersion == "25.05"
  && !darwin.config.programs.tmux.secureSocket
);
pkgs.writeText "home-portability" (
  builtins.toJSON (
    map builtins.unsafeDiscardStringContext [
      standalone.activationPackage.drvPath
      minimal.activationPackage.drvPath
      custom.activationPackage.drvPath
      alice.home.activationPackage.drvPath
      bob.home.activationPackage.drvPath
      darwin.activationPackage.drvPath
      qemu.config.home-manager.users.alice.home.activationPackage.drvPath
      apple.config.home-manager.users.alice.home.activationPackage.drvPath
    ]
  )
)
