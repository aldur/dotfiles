{
  inputs,
  pkgs,
  pkgsUnstable,
  ...
}:
{
  nixpkgs.overlays = [
    (import ../../overlays/darwin/jailed-lazyvim.nix { inherit inputs pkgs pkgsUnstable; })
    (_final: prev: {
      # The Rosetta builder uses Virtualization.framework and only needs qemu-img.
      lima = prev.runCommand prev.lima.name {
        inherit (prev.lima) meta version pname;
        disallowedReferences = [ prev.lima prev.qemu ];
      } ''
        cp -R ${prev.lima} "$out"
        chmod u+w "$out/bin/limactl"
        substituteInPlace "$out/bin/limactl" \
          --replace-fail "${prev.qemu}/bin" "${prev.qemu-utils}/bin" \
          --replace-fail "${prev.lima}/bin" "$out/bin"
      '';
    })
  ];
}
