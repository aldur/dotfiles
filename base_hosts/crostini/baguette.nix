# What only the Baguette image needs, on top of crostini.nix. The LXC
# container does not import this file.
{
  config,
  inputs,
  pkgs,
  ...
}:
{
  imports = [ inputs.nixos-crostini.nixosModules.baguette ];

  users.users.${config.mainUser}.crostini.enable = true;

  services.udev.extraRules = ''
    KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="1050", MODE="0660", GROUP="users"
  '';

  programs.git.package = pkgs.gitMinimal-runtime;

  virtualisation.buildMemorySize = 1024 * 8;
  virtualisation.diskImageSize = 1024 * 16;

  # This guest has no swap. Parallel Rust builds exhausted RAM and killed
  # the rebuild client in garcon's cgroup. Leave room for the live session;
  # an oversized daemon build may fail at the cap instead of exhausting RAM.
  nix.settings = {
    max-jobs = 1;
    cores = 2;
  };
  systemd.services.nix-daemon.serviceConfig = {
    MemoryHigh = "60%";
    MemoryMax = "70%";
  };

  # The root of the image. The setuid files live in /run/wrappers and the
  # device nodes in /dev, both their own mounts. systemd-remount-fs applies
  # the flags after the kernel mounts the root. The LXC guest gets its root
  # from the host, so this file, not crostini.nix.
  fileSystems."/".options = [
    "nosuid"
    "nodev"
  ];
}
