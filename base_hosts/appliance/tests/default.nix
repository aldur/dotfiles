{
  configuration,
  directory,
  inputs,
  name,
  pkgs,
  specialArgs,
}:
let
  baguetteProbe = import (directory + /tests/baguette-boot.nix) { inherit (configuration) pkgs; };
in
{
  baguette-boot = inputs.nixos-crostini.lib.mkBaguetteSmokeTest (
    baguetteProbe
    // {
      configuration = configuration.extendModules {
        modules = [
          {
            baguette.imageCompression.level = pkgs.lib.mkForce 3;
            # The release metadata changes on every commit.
            environment.etc."appliance-release".enable = false;
          }
        ];
      };
      name = "${name}-baguette-smoke";
      probeFiles = (baguetteProbe.probeFiles or { }) // {
        "appliance-state.sh" = "${./state.sh}";
      };
      extraProbe =
        builtins.readFile ./isolation.sh + builtins.readFile ./baguette.sh + baguetteProbe.extraProbe;
    }
  );
  qemu-boot = import (directory + /tests/qemu-boot.nix) {
    inherit pkgs specialArgs;
    testModule = {
      imports = [ ./compressed-store.nix ];
      environment.etc = {
        "appliance-release".enable = false;
        "appliance-isolation.sh".source = ./isolation.sh;
        "appliance-state.sh".source = ./state.sh;
      };
    };
  };
}
