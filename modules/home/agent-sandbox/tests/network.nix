{ pkgs, lib }:
let
  sandbox = import ../package.nix { inherit pkgs lib; } {
    enableDbus = false;
    profiles.codex.stateKind = "codex";
    profiles.custom = {
      stateKind = "codex";
      allowedHosts = [ "custom.test" ];
    };
    profiles.offline = {
      stateKind = "codex";
      allowedHosts = [ ];
    };
    profiles.hooks = {
      allowNixDaemon = false;
      runtimeAllowlist = [ "activity.sock" ];
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "agent-sandbox-network";
  defaults.virtualisation.diskImage = null;
  defaults.nix.enable = false;
  # TCG also runs this check on builders without /dev/kvm or /dev/net/tun.
  requiredFeatures.kvm = false;
  globalTimeout = 1200;
  nodes.machine = { ... }: {
    networking.useDHCP = false;
    networking.firewall.enable = false;
    networking.resolvconf.enable = false;
    services.resolved.enable = false;
    users.users.tester = {
      isNormalUser = true;
      uid = 1000;
    };
    boot.kernelModules = [ "tun" "nf_tables" ];
    environment.systemPackages = [
      pkgs.python3
      pkgs.iproute2
      pkgs.dnsmasq
      pkgs.dig
    ];
    virtualisation.memorySize = 1024;
  };
  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.succeed("${pkgs.python3}/bin/python3 ${./network.py} ${lib.getExe sandbox} ${../network.py}", timeout=600)
  '';
}
