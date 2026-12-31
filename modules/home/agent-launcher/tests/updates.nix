{ lib, runCommand }:
let
  version = "1.2.3";
  asset = {
    name = "fixture";
    digest = "sha256:" + lib.concatStrings (lib.replicate 64 "a");
  };
  release = {
    tag_name = "v${version}";
    assets = [ asset ];
  };
  fixture =
    metadata:
    import ../release.nix {
      source = null;
      pkgs = {
        inherit lib;
        fetchurl = lib.id;
      };
      read = _: builtins.toJSON metadata;
    };
  github = metadata: (fixture metadata).github "org/repo" "v" "fixture";
  fails = value: !(builtins.tryEval value).success;
  agy =
    isAarch64:
    import ../../agy/update.nix (
      (fixture release)
      // {
        pkgs = {
          inherit lib;
          stdenv.hostPlatform = { inherit isAarch64; };
          antigravity-cli.overrideAttrs = lib.id;
          fetchurl = lib.id;
        };
        read = _: version;
        json = _: {
          inherit version;
          platforms = lib.genAttrs [ "linux-arm" "linux-x64" ] (platform: {
            url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-123/${platform}/cli.tar.gz";
            sha512 = platform;
          });
        };
      }
    );
  codex = import ../../codex/update.nix {
    pkgs.stdenv.hostPlatform.parsed.cpu.name = "x86_64";
    pkgs.stdenvNoCC.mkDerivation = lib.id;
    github =
      repo: prefix: file:
      assert repo == "openai/codex" && prefix == "rust-v";
      assert file == "codex-package-x86_64-unknown-linux-musl.tar.zst";
      github release;
  };
  dependency = {
    inherit version;
    resolved = "fixture.tgz";
  };
  pi =
    tarball:
    import ../../../../packages/pi/update {
      pkgs = {
        lib = lib // {
          importJSON = _: {
            packages = {
              "" = { inherit version; };
              "node_modules/example" = dependency;
              "node_modules/other" = dependency // {
                integrity = "original";
              };
            };
          };
        };
        importNpmLock.buildNodeModules = lib.id;
      };
      github =
        _: _: _:
        github release;
      json = _: {
        dist = {
          inherit tarball;
          integrity = "added";
        };
      };
    };
  packages = (pi "fixture.tgz").packageLock.packages;
  claude =
    latest:
    import ../../claude/update.nix (
      (fixture release)
      // {
        pkgs = {
          inherit lib;
          claude-code.override = lib.id;
        };
        read = _: latest;
        json = _: { inherit version; };
      }
    );
in
assert (agy true).src.sha512 == "linux-arm";
assert (agy false).src.sha512 == "linux-x64";
assert codex.version == version;
assert (github release).src.url == "https://github.com/org/repo/releases/download/v1.2.3/fixture";
assert fails (github (release // { assets = [ ]; }));
assert fails (
  github (
    release
    // {
      assets = [
        asset
        asset
      ];
    }
  )
);
assert fails (github (release // { assets = [ (asset // { digest = null; }) ]; }));
assert fails (github (release // { tag_name = "vbroken"; })).version;
assert (claude version).manifest.version == version;
assert fails (claude "1.2.4");
assert packages."node_modules/example".integrity == "added";
assert packages."node_modules/other".integrity == "original";
assert fails (pi "different.tgz").packageLock.packages."node_modules/example";
runCommand "agent-yolo-updates" { } "touch $out"
