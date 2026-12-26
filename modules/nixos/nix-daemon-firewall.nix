{
  config,
  lib,
  pkgs,
  ...
}:
let
  resolvers =
    if config.services.resolved.enable then [ "127.0.0.53" ] else config.networking.nameservers;
  dns = address: ''
    ${
      if lib.hasInfix ":" address then "ip6" else "ip"
    } daddr ${address} meta l4proto { tcp, udp } th dport 53 accept
  '';
  rules = pkgs.writeText "nix-daemon.nft" ''
    destroy table inet nix_daemon
    table inet nix_daemon {
      chain output {
        type filter hook output priority filter; policy accept;
        socket cgroupv2 level 2 "system.slice/nix-daemon.service" jump downloads
      }
      chain downloads {
        ${lib.concatMapStrings dns resolvers}
        fib daddr type local reject
        ${builtins.readFile ../shared/reject-private.nft}
      }
    }
  '';
in
{
  options.hardening.nixDaemonFirewall.enable = lib.mkOption {
    type = lib.types.bool;
    default = !(config.hardening.foreignKernel or false) && !config.boot.isContainer;
    description = "Limit Nix daemon downloads to public addresses and configured DNS resolvers.";
  };

  config = lib.mkIf (config.nix.enable && config.hardening.nixDaemonFirewall.enable) {
    # Install the rules after systemd creates the service cgroup on each start.
    systemd.services.nix-daemon.serviceConfig.ExecStartPre = [
      "${pkgs.nftables}/bin/nft -f ${rules}"
    ];
  };
}
