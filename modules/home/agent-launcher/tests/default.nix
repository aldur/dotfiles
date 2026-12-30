{
  pkgs,
  lib,
  runCommand,
}:
let
  client =
    version:
    runCommand "fixture-${version}"
      {
        inherit version;
        pname = "fixture";
      }
      ''
        mkdir -p "$out/bin"
        touch "$out/bin/probe"
        chmod +x "$out/bin/probe"
      '';
  pinned = (client "2.0.0").overrideAttrs { isPinned = true; };
  # Record the launch command before the sandbox starts.
  wrapper = import ../. {
    inherit pkgs;
    agent = "probe";
    describe = "Test the wrapper";
    client = pinned;
    update = ../../codex/update.nix;
    sandbox = true;
    sandboxPackage = pkgs.writeShellScriptBin "test-sandbox" "exit 1";
    launchPrefix = {
      command = [
        "${pkgs.coreutils}/bin/printf"
        "%s\\0"
      ];
      flags.trace = "Trace the launch";
    };
  };
in
runCommand "agent-yolo-launcher"
  {
    launcher = lib.getExe wrapper;
    flags = lib.concatStringsSep " " wrapper.wrapperFlags;
    options = lib.concatStringsSep " " wrapper.wrapperOptions;
    inherit pinned;
    older = client "1.99.0";
    equal = client "2.0.0";
    newer = client "2.1.0";
    malformed = client "3.0";
  }
  ''
    export HOME=$TMPDIR
    ${lib.getExe pkgs.python3} ${./launcher.py}
    touch "$out"
  ''
