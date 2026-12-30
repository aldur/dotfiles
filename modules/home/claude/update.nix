{
  pkgs,
  read,
  json,
  version,
  ...
}:
let
  base = "https://downloads.claude.ai/claude-code-releases";
  latest = version (pkgs.lib.trim (read (base + "/latest")));
  manifest = json (base + "/" + latest + "/manifest.zst.json");
in
assert manifest.version == latest;
pkgs.claude-code.override { inherit manifest; }
