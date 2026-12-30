{
  pkgs,
  github,
  json,
  ...
}:
let
  release = github "earendil-works/pi" "v" "pi-coding-agent-install-package-lock.json";
  lock = pkgs.lib.importJSON release.src;
  package = lock.packages."";
  # Pi omits integrity hashes for its own packages from the release lock.
  withIntegrity =
    path: dep:
    if path == "" || dep ? integrity then
      dep
    else
      let
        name = pkgs.lib.removePrefix "node_modules/" path;
        dist = (json "https://registry.npmjs.org/${name}/${dep.version}").dist;
      in
      assert dist.tarball == dep.resolved;
      dep // { inherit (dist) integrity; };
in
assert package.version == release.version;
pkgs.importNpmLock.buildNodeModules {
  inherit package;
  inherit (pkgs) nodejs;
  packageLock = lock // {
    packages = builtins.mapAttrs withIntegrity lock.packages;
  };
  derivationArgs = {
    pname = "pi-coding-agent";
    nativeBuildInputs = [ pkgs.makeWrapper ];
    npmRebuildFlags = [ "--ignore-scripts" ];
    postInstall = ''
      dist=$out/node_modules/@earendil-works/pi-coding-agent/dist
      substituteInPlace $dist/core/auth-storage.js ${import ./auth-patch.nix}
      makeWrapper ${pkgs.nodejs}/bin/node $out/bin/pi --add-flags $dist/cli.js
      test $($out/bin/pi --version) = $version
    '';
  };
}
