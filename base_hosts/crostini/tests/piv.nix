# The YubiKey path of the guest, with a CanoKey in place of the key. QEMU
# emulates the CanoKey, an open CCID token with a PIV applet that answers
# the Yubico version and serial commands. pcscd runs under ../pcscd.nix,
# yubikey-agent under the NixOS module, as in the guest. yubico-piv-tool
# provisions slot 9a the way `yubikey-agent -setup` does. An SSH login through
# the agent signs with the card after PIN entry in the GCR dialog.
# The test cannot cover the firmware of a real key.
{ pkgs }:
let
  loginTest = pkgs.writeShellScript "piv-login" ''
    set -eu
    systemctl --user import-environment DISPLAY XAUTHORITY
    restart_agent() {
      systemctl --user restart yubikey-agent
      timeout 5 bash -c 'until test -S "$SSH_AUTH_SOCK"; do sleep 0.02; done'
    }

    start_login() {
      timeout 15 ssh -o StrictHostKeyChecking=no -o BatchMode=yes localhost id -un &
      pid=$!
      timeout 10 xdotool search --sync --onlyvisible --class gcr-prompter windowfocus
    }

    sign_in() {
      start_login
      xdotool type 123456
      xdotool key Return
      wait "$pid"
    }

    restart_agent
    start_login
    xdotool key Escape
    if wait "$pid"; then exit 1; fi

    sign_in
    restart_agent
    sign_in
  '';
  managementKey = "010203040506070801020304050607080102030405060708";
  agentSock = "/run/user/1000/yubikey-agent/yubikey-agent.sock";
in
pkgs.testers.runNixOSTest {
  name = "crostini-piv";
  defaults.virtualisation.diskImage = null;
  defaults.nix.enable = false;

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [ ../pcscd.nix ];
      networking.useDHCP = false;
      services.yubikey-agent.enable = true;
      fonts.fontconfig.enable = true;
      services.openssh.enable = true;
      environment.systemPackages = [
        pkgs.xvfb-run
        pkgs.xdotool
        pkgs.opensc
        pkgs.yubico-piv-tool
      ];

      users.users.tester = {
        isNormalUser = true;
        uid = 1000;
        # The user manager, and with it yubikey-agent, starts at boot.
        linger = true;
      };

      virtualisation.qemu.package = lib.mkForce (pkgs.qemu_test.override { canokeySupport = true; });
      virtualisation.qemu.options = [
        "-device nec-usb-xhci,id=xhci"
        # The device creates its state file when it is missing.
        "-device canokey,bus=xhci.0,file=\${TMPDIR:-/tmp}/canokey-file"
      ];
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("pcscd.socket")
    machine.wait_for_unit("yubikey-agent.service", user="tester")

    def as_tester(command):
        return machine.succeed(f"su - tester -c 'XDG_RUNTIME_DIR=/run/user/1000 SSH_AUTH_SOCK=${agentSock} {command}'")

    # The card is there, through pcscd.
    readers = machine.succeed("opensc-tool --list-readers")
    assert "Canokey" in readers, readers
    tool = "yubico-piv-tool --reader Canokey"
    version = machine.succeed(f"{tool} -a version")
    assert "version" in version, version

    # Slot 9a as `yubikey-agent -setup` fills it: an EC P-256 key with the
    # PIN asked once per session and no touch, plus a self-signed
    # certificate. Use a short name to keep the certificate response
    # off the CanoKey USB packet boundary.
    machine.succeed(
        f"{tool} -a generate -s 9a -A ECCP256 --pin-policy=once --touch-policy=never"
        f" --key=${managementKey} -o /tmp/9a.pub",
        f"{tool} -a verify-pin -P 123456 -a selfsign-certificate -s 9a"
        f" -S /CN=piv/ -i /tmp/9a.pub -o /tmp/9a.crt",
        f"{tool} -a import-certificate -s 9a --key=${managementKey} -i /tmp/9a.crt",
    )

    # The agent serves the key of the slot.
    pub = as_tester("ssh-add -L").strip()
    assert pub.startswith("ecdsa-sha2-nistp256 "), pub
    assert "PIV Slot 9a" in pub, pub

    # Only the card can authenticate this login.
    machine.succeed(
        "install -d -m 700 -o tester -g users ~tester/.ssh",
        f"echo '{pub}' > ~tester/.ssh/authorized_keys",
        "chown tester:users ~tester/.ssh/authorized_keys",
    )
    who = as_tester("xvfb-run ${loginTest}")
    assert who.splitlines() == ["tester", "tester"], who

    # The restrictions are in the running unit. systemd prints the
    # normalized values.
    show = machine.succeed(
        "systemctl show pcscd.service -p User -p DevicePolicy -p DeviceAllow -p RestrictAddressFamilies -p IPAddressDeny"
    )
    for want in [
        "User=pcscd",
        "DevicePolicy=closed",
        "DeviceAllow=char-usb_device rw",
        "RestrictAddressFamilies=AF_NETLINK AF_UNIX",
    ]:
        assert want in show, show

    # systemd may return the IPv4 and IPv6 deny rules in either order.
    properties = dict(line.split("=", 1) for line in show.splitlines())
    assert set(properties["IPAddressDeny"].split()) == {"0.0.0.0/0", "::/0"}, show

    # Add a second reader after login so the agent can only select the CanoKey.
    machine.send_monitor_command("device_add usb-ccid,bus=xhci.0,id=reader1")
    machine.wait_until_succeeds("opensc-tool --list-readers | grep -q Gemalto")
    readers = machine.succeed("opensc-tool --list-readers")
    assert "Canokey" in readers and readers.count("Gemalto") == 1, readers

    failed = machine.succeed("systemctl list-units --state=failed --no-legend --plain")
    assert failed.strip() == "", failed
  '';
}
