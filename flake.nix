{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    nixpkgs-darwin.url = "github:NixOS/nixpkgs/nixpkgs-26.11";
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    systems.url = "github:nix-systems/default";
    flake-utils = {
      url = "github:numtide/flake-utils";
      inputs.systems.follows = "systems";
    };
    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixCats.url = "github:BirdeeHub/nixCats-nvim";

    clipshare = {
      url = "github:aldur/clipshare";
      inputs.flake-utils.follows = "flake-utils";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    dashp = {
      url = "github:aldur/dashp";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    detnix = {
      url = "github:DeterminateSystems/nix-src";
      inputs = {
        nixpkgs.follows = "nixpkgs";

        nixpkgs-regression.follows = "";
        nixpkgs-23-11.follows = "";
        flake-parts.follows = "";
        git-hooks-nix.follows = "";
      };

    };

    # preservation has no inputs of its own (pure NixOS module).
    preservation.url = "github:nix-community/preservation";

    # SSH signing keys registered on GitHub, rendered into git's
    # allowed-signers file; refresh with `nix flake update gh-signing-keys`.
    gh-signing-keys = {
      url = "file+https://api.github.com/users/aldur/ssh_signing_keys";
      flake = false;
    };
  };
  outputs =
    {
      self,
      flake-utils,
      nixpkgs,
      nixpkgs-darwin,
      nixpkgs-unstable,
      ...
    }@inputs:
    (flake-utils.lib.eachDefaultSystem
      (
        system:
        let
          pkgsArgs = {
            inherit system;
            overlays = import ./overlays { inherit self; };
          };

          pkgsBase = if nixpkgs.lib.hasSuffix "-darwin" system then nixpkgs-darwin else nixpkgs;
          pkgs = import pkgsBase pkgsArgs;
          pkgsUnstable = import nixpkgs-unstable pkgsArgs;
          lazyvims = pkgs.callPackage ./packages/lazyvim/lazyvim.nix { inherit inputs pkgsUnstable; };
          qemu-vm = pkgs.callPackage ./packages/qemu-vm/qemu-vm.nix { inherit inputs; };

          # Only the overlay's attribute names matter; the values come from
          # `pkgs`, which already has it applied. Fed `pkgs` as both arguments so
          # the enumeration keeps working if the overlay ever consults
          # `final`/`prev` at its top level.
          overlayPackages = builtins.intersectAttrs (import ./overlays/packages.nix {
            inherit self;
          } pkgs pkgs) pkgs;

          # Bound here rather than inline below so the pinned-packages check can
          # walk the same set without going through `self`.
          #
          # Export each overlay package that has a pin: nix-update reads only
          # `packages`, and utils/update-pin-legs.nix fails if one is absent.
          # The export of the other overlay packages is optional.
          packages = {
            inherit (lazyvims) lazyvim lazyvim-light;
            inherit (pkgs)
              beancount-language-server # from aldur/beancount-language-server
              nomicfoundation-solidity-language-server
              claude-skills # consumed by modules/home/claude
              shrink-pdf
              solidity-docset
              remarks
              flatten-pdf
              watermark-pdf
              qr-encode
              flake-lock-cooldown
              git-verify-ssh
              update-pins # runs a flake's `updatePins` bump legs locally
              aldurs-dotfiles-version
              llmcat
              taskmd-ui
              agent-log # one picker over claude, pi and codex conversations
              tavily-cli
              ;
            llm = pkgs.llmWithPlugins;
            pi = pkgs.callPackage ./packages/pi/standalone.nix { };
            pi-offline = pkgs.writeArgcApplication {
              name = "pi-offline";
              runtimeInputs = [
                pkgs.caddy
                pkgs.coreutils
              ];
              text = ''
                dotfiles=${self}
              '' + builtins.readFile ./base_hosts/pi-container/pi-offline;
            };
            pi-yolo = import ./packages/pi/yolo.nix {
              inherit pkgs;
              inherit (packages) pi;
              sandboxPackage = self.legacyPackages.${system}.agent-sandbox;
            };
          }
          // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
            inherit (pkgs) uvc-util c920-defaults;
          }
          //
            pkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.isDarwin && pkgs.stdenv.hostPlatform.isAarch64)
              {
                inherit (pkgs) llm-mlx llm-apple-foundation;
                mlx = pkgs.python3.pkgs.mlx;
              }
          // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
            inherit (pkgs) faraday usrbin;
          };
        in
        {
          inherit packages;

          # Legacy packages are not automatically flake-checked
          legacyPackages = {
            inherit qemu-vm;

            # Every package here that fetches a pinned source, with the
            # `passthru.updatePin` it carries. Merged across systems into the
            # top-level `updatePins` output that CI reads.
            discoveredPins = self.lib.updatePins.discover { inherit (pkgs) lib; } {
              inherit self packages overlayPackages;
              inherit (pkgs.stdenv) hostPlatform;
            };
          }
          // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux (
            let
              home = self.lib.mkHome { inherit system; };
              # Share the Home Manager profiles with standalone launches and evaluations.
              agentHome =
                (self.lib.mkHome {
                  inherit system;
                  modules = [
                    {
                      programs = {
                        aldur.claude-code.enable = true;
                        aldur.codex.enable = true;
                        pi.enable = true;
                      };
                    }
                  ];
                }).config;
              sandbox = agentHome.programs.agent-sandbox;
            in
            {
              homeConfiguration = home;
              agent-sandbox = sandbox.package;
              codex-yolo = sandbox.launchers.codex;
              claude-yolo = sandbox.launchers.claude;
              home = home.activationPackage;
              evalHarnesses =
                agentHome.programs.aldur.claude-code.evalHarnesses
                // agentHome.programs.aldur.codex.evalHarnesses
                // agentHome.programs.pi.evalHarnesses;
              # Evaluations use a private Nix store and no session bus.
              evalSandbox =
                pkgs.lib.makeOverridable
                  (import ./modules/home/agent-sandbox/package.nix {
                    inherit pkgs;
                    inherit (pkgs) lib;
                  })
                  {
                    enableDbus = false;
                    privateStore = true;
                    profiles = {
                      claude.stateKind = "claude";
                      codex.stateKind = "codex";
                    };
                  };
            }
          );

          checks = import ./checks {
            inherit
              pkgs
              pkgsUnstable
              self
              inputs
              packages
              overlayPackages
              ;
          };

          apps =
            pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
              home = {
                type = "app";
                program = "${self.legacyPackages.${system}.home}/activate";
              };
            }
            // {
              validate-claude-settings = {
                type = "app";
                program =
                  let
                    script = pkgs.writeShellApplication {
                      name = "validate-claude-settings";
                      runtimeInputs = [
                        pkgs.curl
                        pkgs.check-jsonschema
                      ];
                      text = ''
                        settings="''${1:-$HOME/.claude/settings.json}"
                        if [ ! -f "$settings" ]; then
                          echo "error: $settings does not exist" >&2
                          exit 1
                        fi
                        schema=$(mktemp)
                        trap 'rm -f "$schema"' EXIT
                        curl -sSL --fail \
                          "https://json.schemastore.org/claude-code-settings.json" \
                          -o "$schema"
                        check-jsonschema --schemafile "$schema" "$settings"
                      '';
                    };
                  in
                  "${script}/bin/validate-claude-settings";
              };
            }
            // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
              # Boots a live guest through the qemu-vm launcher and probes its
              # sandbox. Not a check: it needs the hypervisor, sandbox-exec and
              # the network. See packages/qemu-vm/sandbox-check.
              qemu-vm-sandbox-check = {
                type = "app";
                program = "${qemu-vm.sandboxCheck}/bin/qemu-vm-sandbox-check";
              };
            };
        }
      )
    )
    // {
      templates = {
        vm-nogui = {
          path = ./base_hosts/qemu;
          description = "A QEMU VM";
        };
        lxc-nixos = {
          path = ./base_hosts/crostini;
          description = "An lxc-nixos container to run in ChromeOS Crostini";
        };
        apple-container = {
          path = ./base_hosts/apple-container;
          description = "A NixOS OCI image to run in Apple `container`";
        };
      };

      utils.github-keys = import ./utils/github-keys.nix;

      overlays = {
        mlx = import ./overlays/mlx.nix { nixpkgs = nixpkgs-darwin; };
      };

      # The CI bump matrix, derived from the `passthru.updatePin` each pinned
      # package carries — see .github/workflows/update-pinned-packages.yml.
      # Read with `nix eval --json .#updatePins`.
      # Run a leg locally with `nix run .#update-pins -- <package>`.
      updatePins = self.lib.updatePins.mkLegs { inherit (nixpkgs) lib; } {
        linux = self.legacyPackages.x86_64-linux.discoveredPins;
        darwin = self.legacyPackages.aarch64-darwin.discoveredPins;
        cooldown = {
          days = 3;
          exemptOwners = [ "aldur" ];
        };
      };

      homeConfigurations = {
        aldur = self.legacyPackages.x86_64-linux.homeConfiguration;
        aldur-aarch64 = self.legacyPackages.aarch64-linux.homeConfiguration;
      };

      homeModules.default = ./modules/home/home.nix;

      lib = {
        mkGuiAppliance = import ./utils/gui-appliance.nix;
        mkHome = import ./utils/mk-home.nix { inherit inputs; };

        # Render an authorized_keys file without changing key order, options,
        # or comments. Keep the trailing newline, including for an empty list.
        authorizedKeysText = keys: builtins.concatStringsSep "\n" keys + "\n";

        programs = {
          git = import ./modules/shared/programs/git.nix;
          tmux = import ./modules/shared/programs/tmux.nix;
        };

        mkMlxOverlay =
          args:
          import ./overlays/mlx.nix (
            {
              nixpkgs = nixpkgs-darwin;
              # To override Python version and wheel hash:
              #     wheelPythonVersion = "3.14";
              #     wheelHash = "sha256-…"; # the matching cp314 mlx wheel on PyPI
            }
            // args
          );

        overrideUntilUpgrade = import ./utils/override-until-upgrade.nix;

        # The pin-bump machinery, for a flake that wants an `updatePins`
        # output of its own; see packages/update-pins/README.md.
        updatePins = {
          discover = import ./utils/discover-pins.nix;
          mkLegs = import ./utils/update-pin-legs.nix;
          validate = import ./utils/validate-pins.nix;
        };

        # Build `specialArgs` for a descendant flake (e.g. those in
        # `base_hosts`): merge its own inputs with this flake's, the latter
        # winning so `self` resolves to aldur-dotfiles. Encodes the merge
        # order once so consumers can't get it backwards.
        mkSpecialArgs = hostInputs: {
          inputs = hostInputs // inputs;
        };

        # The outputs of a `qemu-vm` guest flake (base_hosts/qemu, or a flake
        # that consumes this one). See utils/qemu-guest.nix.
        mkQemuGuest = import ./utils/qemu-guest.nix {
          inherit self nixpkgs flake-utils;
        };

        # An app that writes the SBOM of the runtime closure of a NixOS
        # configuration. CI attests it to the image it publishes. See
        # utils/sbom.nix.
        mkSbomApp = import ./utils/sbom.nix { inherit nixpkgs; };
      };

      nixosModules = {
        hardening = ./modules/nixos/hardening.nix;
        default = ./modules/nixos/configuration.nix;
        ssh = ./modules/nixos/ssh-policy.nix;
        audit = ./modules/nixos/audit.nix;
        docker = ./modules/nixos/docker.nix;
        pragmatism = ./modules/nixos/pragmatism.nix;
        apparmor = ./modules/nixos/apparmor.nix;
        default-editor = ./modules/nixos/default_editor.nix;
        qemu-guest = ./modules/nixos/qemu-guest.nix;
        cli = { pkgs, lib, ... }: {
          environment.systemPackages = (import ./modules/shared/environment.nix { inherit pkgs lib; }).cli;
        };
        environment = { pkgs, lib, ... }: {
          environment.systemPackages =
            (import ./modules/shared/environment.nix { inherit pkgs lib; }).terminfo;
        };

        # Meta-modules: each export pulls in the upstream preservation
        # module alongside our config layer. Consumers just import the
        # one entry from `aldur-dotfiles.nixosModules` and get both.
        preservation-system = {
          imports = [
            inputs.preservation.nixosModules.preservation
            ./modules/nixos/preservation-system.nix
          ];
        };
        preservation-user = {
          imports = [
            inputs.preservation.nixosModules.preservation
            ./modules/nixos/preservation-user.nix
          ];
        };
      };

      darwinModules.default = ./modules/darwin/configuration.nix;
    };
}
