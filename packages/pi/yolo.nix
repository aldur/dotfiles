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
  selectProvider = pkgs.runCommandLocal "pi-select-provider" { } ''
    substitute ${./select-provider.py} $out --replace-fail '@fzf@' ${lib.escapeShellArg (lib.getExe pkgs.fzf)}
    ${pkgs.python3}/bin/python3 -I ${./tests/test_select_provider.py} $out
  '';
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
    prepare = {
      options."auth-provider*" = "<NAME> Expose only this Pi provider's credentials (repeatable; alias, 'none', or 'all')";
      command = [
        "${pkgs.python3}/bin/python3"
        "-I"
        (toString selectProvider)
      ];
    };
    update = ./update;
  };
  options = names: lib.escapeShellArgs (map (name: "--${name}") names);
in
wrapper.overrideAttrs (old: {
  passthru = old.passthru // { inherit sandboxPi; };
  buildCommand = old.buildCommand + ''
    cat >> $out/share/fish/vendor_completions.d/pi-yolo.fish <<'FISH'
    set -l flags ${options wrapper.wrapperFlags}
    set -l options ${options wrapper.wrapperOptions}
    ${builtins.readFile ./completions/pi-yolo.fish}
    FISH
  '';
})
