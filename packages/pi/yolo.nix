{
  pkgs,
  pi,
  sandboxPackage,
  sandbox ? true,
  launchPrefix ? null,
}:
let
  inherit (pkgs) lib;
  sandboxPi = pi.override {
    selfUpdates = false;
    sandboxClient = true;
  };
  wrapper = import ../../modules/home/agent-launcher {
    inherit
      pkgs
      sandboxPackage
      sandbox
      launchPrefix
      ;
    agent = "pi";
    client = pkgs.pi-coding-agent;
    describe = "Run Pi in the agent sandbox";
    command = lib.getExe sandboxPi;
    hostCommand = lib.getExe pi;
    update = ./update;
  };
  options = names: lib.escapeShellArgs (map (name: "--${name}") names);
in
wrapper.overrideAttrs (old: {
  buildCommand = old.buildCommand + ''
    cat >> $out/share/fish/vendor_completions.d/pi-yolo.fish <<'FISH'
    set -l flags ${options wrapper.wrapperFlags}
    set -l options ${options wrapper.wrapperOptions}
    ${builtins.readFile ./completions/pi-yolo.fish}
    FISH
  '';
})
