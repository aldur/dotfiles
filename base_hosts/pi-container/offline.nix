{
  packages,
  localName,
}:
let
  pi = (import ./flake.nix).outputs {
    aldur-dotfiles = builtins.getFlake (toString ../..);
  };
in
pi.lib.${builtins.currentSystem}.mkImage {
  inherit localName;
  offline = true;
  extraPackages =
    pkgs:
    let
      inherit (pkgs.lib) attrByPath splitString;
      package = name: attrByPath (splitString "." name) (throw "Unknown package: ${name}") pkgs;
    in
    if packages == "" then [ ] else map package (splitString " " packages);
}
