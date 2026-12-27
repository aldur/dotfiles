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
    inherit pkgs sandboxPackage sandbox launchPrefix;
    agent = "pi";
    client = pkgs.pi-coding-agent;
    describe = "Run Pi in the agent sandbox";
    text = ''
      exec "''${launch[@]}" "''${sandbox[@]}" ${lib.getExe launcher} "$@"
    '';
  };
in
wrapper.overrideAttrs (old: {
  buildCommand = old.buildCommand + ''
    cat >> $out/share/fish/vendor_completions.d/pi-yolo.fish <<'FISH'
    function __dotfiles_pi_yolo_wrapper
        set -l skip 0
        set -l words (commandline -opc)
        for word in $words[2..-1]
            if test $skip = 1
                set skip 0
                continue
            end
            switch $word
                case ${lib.concatMapStringsSep " " (name: "--${name}") wrapper.wrapperFlags}
                case ${lib.concatMapStringsSep " " (name: "--${name}") wrapper.wrapperOptions}
                    set skip 1
                case ${lib.concatMapStringsSep " " (name: "'--${name}=*'") wrapper.wrapperOptions}
                case '*'
                    return 1
            end
        end
        return 0
    end
    complete -c pi-yolo -e
    complete -c pi-yolo -w pi
    complete -c pi-yolo -x -n __dotfiles_pi_yolo_wrapper -a '(_argc_completer)'
    FISH
  '';
})
