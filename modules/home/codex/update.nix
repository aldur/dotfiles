{ pkgs, github, ... }:
let
  cpu = pkgs.stdenv.hostPlatform.parsed.cpu.name;
  release = github "openai/codex" "rust-v" "codex-package-${cpu}-unknown-linux-musl.tar.zst";
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "codex";
  inherit (release) version src;
  dontUnpack = true;
  dontStrip = true;
  nativeBuildInputs = [ pkgs.zstd ];
  installPhase = "mkdir -p $out && tar -xf $src -C $out";
  doInstallCheck = true;
  nativeInstallCheckInputs = [
    pkgs.writableTmpDirAsHomeHook
    pkgs.versionCheckHook
  ];
  versionCheckKeepEnvironment = [ "HOME" ];
  versionCheckProgramArg = "--version";
  meta.mainProgram = "codex";
}
