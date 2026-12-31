{
  source,
  pkgs ? import (builtins.getFlake source) {
    overlays = [ ];
    config.allowUnfreePredicate = p: builtins.elem p.pname [ "claude-code" "antigravity-cli" ];
  },
  read ? url: builtins.readFile (builtins.fetchurl url),
}:
let
  json = url: builtins.fromJSON (read url);
  version =
    value:
    if builtins.match "[0-9]+[.][0-9]+[.][0-9]+" value != null then
      value
    else
      throw "Invalid release version ${value}";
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
      asset = pkgs.lib.findSingle (
        a: a.name == file
      ) (throw "Missing ${file} in ${repo}") (throw "Duplicate ${file} in ${repo}") release.assets;
      tag = release.tag_name;
      digest = asset.digest or null;
    in
    assert pkgs.lib.assertMsg (pkgs.lib.hasPrefix prefix tag) "Unexpected ${repo} tag ${tag}";
    assert pkgs.lib.assertMsg (
      builtins.isString digest && builtins.match "sha256:[0-9a-f]{64}" digest != null
    ) "Missing or invalid SHA-256 for ${file}";
    {
      version = version (pkgs.lib.removePrefix prefix tag);
      src = pkgs.fetchurl {
        url = "https://github.com/${repo}/releases/download/${tag}/${file}";
        sha256 = pkgs.lib.removePrefix "sha256:" digest;
      };
    };
}
