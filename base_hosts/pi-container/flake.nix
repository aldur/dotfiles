{
  description = "Pi containers with online providers and optional offline inference on macOS.";

  inputs.aldur-dotfiles.url = "github:aldur/dotfiles";

  outputs =
    { aldur-dotfiles, ... }:
    let
      inherit (aldur-dotfiles.inputs) flake-utils home-manager;
      # Get the parent and the packages from one dotfiles revision.
      apple-container = (import "${aldur-dotfiles}/base_hosts/apple-container/flake.nix").outputs {
        inherit aldur-dotfiles;
      };
    in
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        targetSystem = apple-container.lib.linuxSystem system;
        base = apple-container.lib.mkConfiguration targetSystem;
        mkImage =
          {
            offline ? false,
            skills ? null,
            extraPackages ? _: [ ],
            localName ? null,
          }:
          import ./image.nix {
            inherit (base) pkgs;
            inherit
              home-manager
              offline
              skills
              extraPackages
              localName
              ;
            inherit (base.config.virtualisation.appleContainer) uid;
            inherit (base._module.args) mkOciArchive;
            baseHome = base.config.home-manager.users.${base.config.mainUser};
            lazyvim-light = aldur-dotfiles.packages.${targetSystem}.lazyvim-light;
            dotfiles = aldur-dotfiles;
          };
        online = mkImage { };
        offline = mkImage { offline = true; };
        mkChecks =
          image:
          base.pkgs.lib.mapAttrs'
            (name: value: {
              name = "${image.variant}-${name}";
              inherit value;
            })
            (
              (import ./tests {
                inherit (base) pkgs;
                inherit image mkImage;
                dotfiles = aldur-dotfiles;
              })
              // {
                hardening = import ./tests/hardening.nix {
                  inherit (base) pkgs;
                  inherit image;
                };
              }
            );
      in
      {
        lib.mkImage = args: (mkImage args).image;

        packages = {
          container-image-online = online.image;
          container-image-offline = offline.image;
          default = online.image;
        };

        checks = mkChecks online // mkChecks offline;
      }
    );
}
