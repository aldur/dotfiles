{
  inputs,
  pkgs,
  pkgsUnstable,
  ...
}:
{
  nixpkgs.overlays = [
    (import ../../overlays/darwin/jailed-lazyvim.nix { inherit inputs pkgs pkgsUnstable; })
    # lima wraps limactl with the full qemu (~2.3GiB closure) for its qemu
    # driver; nix-rosetta-builder only ever uses the Virtualization.framework
    # driver. qemu-utils (~140MiB) keeps qemu-img for disk-image handling.
    (_final: prev: { lima = prev.lima.override { qemu = prev.qemu-utils; }; })
  ];
}
