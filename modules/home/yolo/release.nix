source:
let
  pkgs = import (builtins.getFlake source) {
    overlays = [ ];
    config.allowUnfreePredicate = p: p.pname == "claude-code";
  };
  read = url: builtins.readFile (builtins.fetchurl url);
  json = url: builtins.fromJSON (read url);
  version =
    value:
    assert builtins.match "[0-9]+[.][0-9]+[.][0-9]+" value != null;
    value;
in
{
  inherit
    pkgs
    read
    json
    version
    ;
  github =
    repo: prefix: file:
    let
      release = json "https://api.github.com/repos/${repo}/releases/latest";
      asset = pkgs.lib.findSingle (a: a.name == file) null null release.assets;
      tag = release.tag_name;
    in
    {
      version = version (pkgs.lib.removePrefix prefix tag);
      src = pkgs.fetchurl {
        url = "https://github.com/${repo}/releases/download/${tag}/${file}";
        sha256 = pkgs.lib.removePrefix "sha256:" asset.digest;
      };
    };
}
