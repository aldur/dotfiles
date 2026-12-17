{ config, lib, pkgs, ... }:
let
  # GCR uses generic GTK selectors. Load the style only in the prompt process.
  promptConfig = pkgs.writeTextDir "gtk-3.0/gtk.css" ''
    dialog { background: @theme_base_color; }
    .dialog-vbox { padding: 16px; }
    grid > image { margin-top: 3px; }
    grid > image + label { color: @theme_text_color; }
    grid > image + label + label { margin-bottom: 6px; }
    entry {
      min-height: 38px;
      padding: 0 12px;
      border: 2px solid @borders;
      border-radius: 9px;
      color: @theme_text_color;
    }
    entry:focus { border-color: #1a73e8; box-shadow: none; }
    .dialog-action-box { margin-top: 10px; }
    button { min-height: 36px; padding: 0 18px; border-radius: 20px; }
    button.default:not(:disabled) { background: #185abc; color: white; border-color: transparent; }
    button.default:hover:not(:disabled) { background: #174ea6; }
  '';
  prompter = pkgs.runCommand "gcr-prompt-services" { } ''
    services=share/dbus-1/services
    mkdir -p "$out/$services"
    for file in ${pkgs.gcr_3}/$services/*.service; do
      substitute "$file" "$out/$services/$(basename "$file")" \
        --replace-fail 'Exec=' 'Exec=${pkgs.coreutils}/bin/env XDG_CONFIG_HOME=${promptConfig} '
    done
  '';
in
{
  programs.gnupg.agent.pinentryPackage = lib.mkIf config.services.yubikey-agent.enable pkgs.pinentry-gnome3;
  services.dbus.packages = lib.mkIf config.services.yubikey-agent.enable [ prompter ];

  systemd.services.pcscd.serviceConfig = {
    # libusb opens the reader under /dev/bus/usb. libudev receives the
    # hotplug events over netlink.
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_NETLINK"
    ];
    IPAddressDeny = "any";
    DevicePolicy = "closed";
    DeviceAllow = [ "char-usb_device rw" ];
  };
}
