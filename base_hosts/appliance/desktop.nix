{
  config,
  lib,
  pkgs,
  ...
}:
{
  imports = [ ./qemu.nix ];

  nixpkgs.overlays = [
    (_final: prev:
      let
        runtime = import ../../overlays/runtime-libraries.nix { pkgs = prev; };
        # Keep the name length for the binary path replacement.
        schemas = prev.runCommand prev.xapp.name { disallowedReferences = [ prev.xapp ]; } ''
          mkdir -p $out/share
          cp -r ${prev.xapp}/share/gsettings-schemas $out/share/
        '';
      in
      {
        xfce4-settings = runtime.repoint prev.xfce4-settings [
          {
            oldDependency = prev.xapp;
            newDependency = schemas;
          }
        ];
      }
    )
  ];

  environment = {
    etc."xdg/autostart/appliance.desktop".text = ''
      [Desktop Entry]
      Type=Application
      Name=${config.aldur.appliance.application.meta.description or "Application"}
      Exec=${lib.getExe config.aldur.appliance.application}
      OnlyShowIn=XFCE;
    '';
    xfce.excludePackages = with pkgs; [
      mousepad
      parole
      pavucontrol
      ristretto
      xfce4-appfinder
      xfce4-screenshooter
      xfce4-taskmanager
      xdg-desktop-portal-xapp
    ];
  };

  services = {
    gnome.gnome-keyring.enable = false;
    gvfs.enable = lib.mkForce false;
    tumbler.enable = lib.mkForce false;
    xserver = {
      enable = true;
      desktopManager.xfce = {
        enable = true;
        enableScreensaver = false;
      };
      displayManager.lightdm.enable = true;
    };
    displayManager.autoLogin = {
      enable = true;
      user = config.mainUser;
    };
  };
}
