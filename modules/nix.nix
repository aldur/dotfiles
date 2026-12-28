{
  pkgs,
  pkgsUnstable,
  inputs,
  config,
  lib,
  ...
}:
let
  name = "determinate-nix";
  cfg = config.programs.${name};
in
{
  options.programs.${name} = {
    enable = lib.mkEnableOption "Enable Determinate Nix (without FlakeHub)";
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion =
            config.nix.package.outPath == pkgs.nix.outPath && pkgsUnstable.nix.outPath == pkgs.nix.outPath;
          message = "Select Nix in overlays/default.nix so the system and both package sets use the same runtime.";
        }
      ];

      nix = {
        channel.enable = false;
        # Keep legacy <nixpkgs> lookups on the pinned registry on both platforms.
        nixPath = [ "nixpkgs=flake:nixpkgs" ];

        settings = {
          experimental-features = [
            "nix-command"
            "flakes"
          ];
        };

        package = pkgs.nix;

        optimise = {
          automatic = true;
        };
      };
    }

    # Pin nixpkgs to the flake input's rev, by reference.
    # The narHash lets nix resolve store-first, so no fetch on machines that
    # evaluated the flake; elsewhere it's a one-time tarball per rev.
    {
      nix.registry.nixpkgs.to =
        let
          # The branch this system is actually built from — the darwin
          # binary cache covers nixpkgs-darwin revs, not nixos ones.
          base = if pkgs.stdenv.hostPlatform.isDarwin then inputs.nixpkgs-darwin else inputs.nixpkgs;
        in
        {
          type = "github";
          owner = "NixOS";
          repo = "nixpkgs";
          inherit (base) rev narHash;
        };
    }

    (lib.mkIf cfg.enable {
      nixpkgs.overlays = lib.mkAfter [
        (
          _final: prev:
          let
            detnix = inputs.detnix.packages.${prev.stdenv.hostPlatform.system}.default;
          in
          {
            nix = import ../utils/override-until-upgrade.nix {
              package = detnix;
              version = "3.25.1";
              note = "Build Determinate Nix with its tests enabled before removing the override in modules/nix.nix.";
              replacement = detnix.overrideAttrs { doCheck = false; };
            };
          }
        )
      ];
      # https://docs.determinate.systems/guides/telemetry
      environment.variables = {
        DETSYS_IDS_TELEMETRY = "disabled";
      };
    })
  ];
}
