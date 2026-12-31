{
  pkgs,
  read,
  json,
  version,
  ...
}:
let
  base = "https://storage.googleapis.com/antigravity-public/antigravity-cli";
  latest = version (pkgs.lib.trim (read "${base}/latest"));
  manifest = json "${base}/${latest}/manifest.json";
  platform = if pkgs.stdenv.hostPlatform.isAarch64 then "linux-arm" else "linux-x64";
  asset = manifest.platforms.${platform};
in
assert manifest.version == latest;
assert pkgs.lib.hasPrefix "${base}/${latest}-" asset.url;
pkgs.antigravity-cli.overrideAttrs {
  version = latest;
  src = pkgs.fetchurl { inherit (asset) url sha512; };
}
