{ lib, pkgs, ... }:
{
  virtualisation.qemu.package = lib.mkForce (pkgs.qemu_test.override { canokeySupport = true; });
  virtualisation.qemu.options = [
    "-device nec-usb-xhci,id=xhci"
    "-device canokey,bus=xhci.0,file=\${TMPDIR:-/tmp}/canokey-file"
  ];

  environment.systemPackages = [
    pkgs.opensc
    pkgs.yubico-piv-tool
    (pkgs.writeShellScriptBin "provision-canokey" ''
      set -eu
      key=010203040506070801020304050607080102030405060708
      piv() { yubico-piv-tool --reader Canokey "$@"; }

      # Use a short name to keep the certificate off the USB packet boundary.
      piv -a generate -s 9a -A ECCP256 --pin-policy=once --touch-policy=never --key="$key" -o /tmp/9a.pub
      piv -a verify-pin -P 123456 -a selfsign-certificate -s 9a -S /CN=piv/ -i /tmp/9a.pub -o /tmp/9a.crt
      piv -a import-certificate -s 9a --key="$key" -i /tmp/9a.crt
    '')
  ];
}
