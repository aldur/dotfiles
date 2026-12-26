# NixOS-specific home-manager configuration
{
  config,
  osConfig,
  lib,
  ...
}:
let
  gpg = "${config.programs.gpg.package}/bin/gpg";
  interactive = osConfig.aldur.readOnlyHome.users.${config.home.username}.interactive or false;
in
{
  imports = [
    ../home/home.nix
    ../home/system-settings.nix
  ];

  home.homeDirectory = "/home/${config.home.username}";
  # Decryption also needs the public key. Keep the old trust database and settings out of the view.
  home.activation.checkGpgTrust = lib.mkIf (interactive && config.programs.gpg.enable) (
    lib.hm.dag.entryAfter [ "importGpgKeys" ] ''
      for ring in /run/managed-home-gnupg/pubring.{kbx,gpg}; do
        if [[ -f $ring && ! -L $ring && -s $ring ]]; then
          keys=$(run ${gpg} --batch --no-options --no-default-keyring --keyring "$ring" --armor --export)
          if [[ -n $keys ]]; then
            run ${gpg} --batch --quiet --import <<< "$keys"
          fi
          unset keys
        fi
      done
      run ${gpg} --batch --check-trustdb
    ''
  );
  services.gpg-agent.pinentry.package = osConfig.programs.gnupg.agent.pinentryPackage;
}
