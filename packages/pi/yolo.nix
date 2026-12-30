{
  pkgs,
  pi,
  sandboxPackage,
  sandbox ? true,
  launchPrefix ? null,
}:
let
  inherit (pkgs) lib;
  launcher =
    if sandbox && pkgs.stdenv.hostPlatform.isLinux then
      pi.override {
        selfUpdates = false;
        sandboxClient = true;
      }
    else
      pi;
  wrapper = import ../../modules/home/yolo-script.nix {
    inherit
      pkgs
      sandboxPackage
      sandbox
      launchPrefix
      ;
    agent = "pi";
    client = pkgs.pi-coding-agent;
    describe = "Run Pi in the agent sandbox";
    command = lib.getExe launcher;
    update = ./update.nix;
    updateArgs.authPatch = pkgs.pi-coding-agent.sandboxAuthPatch or "";
  };
  completion =
    builtins.replaceStrings
      [ "@flags@" "@options@" "@assigned@" ]
      [
        (lib.concatMapStringsSep " " (name: "--${name}") wrapper.wrapperFlags)
        (lib.concatMapStringsSep " " (name: "--${name}") wrapper.wrapperOptions)
        (lib.concatMapStringsSep " " (name: "'--${name}=*'") wrapper.wrapperOptions)
      ]
      (builtins.readFile ./completions/pi-yolo.fish);
in
wrapper.overrideAttrs (old: {
  buildCommand = old.buildCommand + ''
    cat >> $out/share/fish/vendor_completions.d/pi-yolo.fish <<'FISH'
    ${completion}
    FISH
  '';
})
