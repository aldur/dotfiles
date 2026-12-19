# Standalone SSH policy: no user accounts or Home Manager configuration.
{ lib, ... }:
{
  services.openssh = {
    enable = lib.mkDefault true;
    allowSFTP = lib.mkDefault false;
    # Only root-managed users.users.<name>.openssh.authorizedKeys are trusted.
    authorizedKeysInHomedir = false;
    settings = {
      # Require a hybrid post-quantum key exchange.
      KexAlgorithms = [
        "mlkem768x25519-sha256"
        "sntrup761x25519-sha512"
        "sntrup761x25519-sha512@openssh.com"
      ];
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };
}
