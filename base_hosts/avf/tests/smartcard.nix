# The smart card and root paths of the guest. vicc, the card emulator of
# vsmartcard, connects to vpcd as the Android app does. QEMU emulates a
# CanoKey in place of the YubiKey. Its PIV applet signs the root login
# through the OpenSC PKCS#11 module. The test cannot cover NFC and the
# Android app.
{ pkgs }:
let
  # The PIN prompt of ssh. Each request leaves a line in the log.
  askpass = pkgs.writeShellScript "askpass" ''
    echo "$*" >> /tmp/askpass.log
    echo 123456
  '';
in
pkgs.testers.runNixOSTest {
  name = "avf-smartcard";
  defaults.virtualisation.diskImage = null;

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [
        ../../../modules/nixos/tests/canokey.nix
        ../smartcard.nix
        ../../../modules/nixos/ssh-policy.nix
        ../../../modules/nixos/ssh-local-root.nix
      ];
      environment.systemPackages = [
        pkgs.vsmartcard-vpcd
      ];
      users.users.aldur.isNormalUser = true;

      # Start pcscd after udev gives it access to the CanoKey.
      services.udev.extraRules = ''
        SUBSYSTEM=="usb", ATTR{idVendor}=="20a0", ATTR{idProduct}=="42d4", SYMLINK+="canokey", TAG+="systemd"
      '';
      systemd.services.pcscd = {
        requires = [ "dev-canokey.device" ];
        after = [ "dev-canokey.device" ];
      };
    };

  testScript = ''
    machine.wait_for_unit("pcscd.service")

    with subtest("the driver of vpcd has only its runtime dependencies"):
        driver = machine.succeed("grep -o '/nix/store/[^ ]*libifdvpcd.so' /etc/reader.conf").strip()
        closure = machine.succeed(f"nix-store -qR {driver}")
        for unwanted in ["-gcc-", "-dev", "python3", "vsmartcard"]:
            assert unwanted not in closure, closure

    with subtest("root logs in with the PIV key"):
        machine.wait_until_succeeds("yubico-piv-tool --reader Canokey -a version")
        machine.succeed("provision-canokey")
        pub = machine.succeed("ssh-keygen -D ${pkgs.opensc}/lib/opensc-pkcs11.so").strip()
        assert pub.startswith("ecdsa-sha2-nistp256 "), pub
        machine.succeed(
            "mkdir -p /etc/ssh/authorized_keys.d",
            f"echo '{pub}' > /etc/ssh/authorized_keys.d/root",
        )

        ssh = "SSH_ASKPASS=${askpass} SSH_ASKPASS_REQUIRE=force ssh -o StrictHostKeyChecking=accept-new"
        uid = machine.succeed(f"su - aldur -c '{ssh} root@.host id -u' < /dev/null")
        assert uid.strip() == "0", uid
        machine.succeed("grep -q PIN /tmp/askpass.log")
        machine.fail(f"su - aldur -c '{ssh} aldur@.host true' < /dev/null")
        machine.succeed("ssh -G github.com | grep -q '^pkcs11provider .*/opensc-pkcs11.so'")

    with subtest("sshd has no network listener"):
        machine.fail("ss -ltn | grep -q ':22 '")
        machine.succeed("test -S /run/ssh-unix-local/socket")

    # A disconnected virtual card can delay each subsequent OpenSC query.
    with subtest("a card connects to vpcd"):
        machine.wait_until_succeeds("ss -ltn | grep -q ':25963 '")
        machine.succeed("systemd-run --unit=vicc vicc --type iso7816 --hostname 127.0.0.1 --port 25963")
        # The columns are: number, card present, features, name.
        machine.wait_until_succeeds("opensc-tool --list-readers | grep -E 'Yes.*Virtual PCD'")
        machine.succeed("systemctl stop vicc")
  '';
}
