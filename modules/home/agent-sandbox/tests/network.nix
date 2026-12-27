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
      runtimeAllowlist = [ "activity.sock" ];
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "agent-sandbox-network";
  defaults.virtualisation.diskImage = null;
  # TCG also runs this check on builders without /dev/kvm or /dev/net/tun.
  requiredFeatures.kvm = false;
  globalTimeout = 1200;
  nodes.machine = { ... }: {
    imports = [ ../../../nixos/nix-daemon-firewall.nix ];
    networking.useDHCP = false;
    networking.nameservers = [ "127.0.0.53" ];
    nix.settings.substituters = lib.mkForce [ ];
    nix.settings.download-attempts = 1;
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
      pkgs.gitMinimal
      pkgs.iproute2
      pkgs.dnsmasq
      pkgs.dig
    ];
    virtualisation.memorySize = 1024;
    virtualisation.graphics = false;
    virtualisation.vlans = [ ];
    boot.consoleLogLevel = lib.mkForce 0;
  };
  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("register-nix-paths.service")
    machine.succeed("${pkgs.python3}/bin/python3 ${./network.py} ${lib.getExe sandbox} ${../network.py} ${pkgs.pkgsStatic.busybox}/bin/wget", timeout=600)
  '';
}
