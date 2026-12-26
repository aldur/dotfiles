# NixOS-specific configuration
{
  inputs,
  lib,
  config,
  pkgsUnstable,
  ...
}:
{
  imports = [
    ../../configuration.nix

    ./agenix.nix
    ./apparmor.nix
    ./default_editor.nix
    ./direnv.nix
    ./documentation.nix
    ./fish.nix
    ./hardening.nix
    ./locales.nix
    ./nix-daemon-firewall.nix
    ./security.nix
    ./ssh.nix
    ./users.nix

    # NixOS-specific modules go here.
    inputs.home-manager.nixosModules.home-manager
    inputs.agenix.nixosModules.default
  ];

  # We use DHCP by default.
  networking.useDHCP = lib.mkDefault true;

  # This value determines the NixOS release with which your system is to be
  # compatible, in order to avoid breaking some software such as database
  # servers. You should change this only after NixOS release notes say you
  # should.
  system.stateVersion = lib.mkDefault "24.11"; # Did you read the comment?

  # Doesn't play nicely with flakes.
  programs.command-not-found.enable = false;

  home-manager.users = lib.genAttrs config.interactiveUsers (_: {
    imports = [ ./home.nix ];
  });

  # Use home-manager.extraSpecialArgs to pass arguments to home.nix
  home-manager.extraSpecialArgs = {
    profile = config.programs.aldur.profile;
    inherit (config.system) stateVersion;
    inherit inputs pkgsUnstable;
  };
}
