{
  pkgs,
  homeFiles,
  homeProfile,
  piConfigSync,
  resetAgentInstructions,
  offline ? false,
}:
uid:
let
  relay = import ./relay.nix { inherit pkgs; };
in
pkgs.writeShellApplication {
  name = "pi-container";
  runtimeInputs = [
    pkgs.coreutils
  ];
  text = ''
    uid=${toString uid}
    home_files=${homeFiles}
    home_profile=${homeProfile}
    sync_config=${pkgs.lib.getExe piConfigSync}
    reset_instructions=${pkgs.lib.getExe resetAgentInstructions}
    relay=${pkgs.lib.optionalString offline (pkgs.lib.getExe relay)}
  '' + builtins.readFile ./entrypoint.sh;
}
