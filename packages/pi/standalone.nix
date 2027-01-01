{ pkgs, ... }@args:
let
  inherit (pkgs) lib;
  pi = pkgs.pi.override (builtins.removeAttrs args [ "pkgs" ]);
  inherit (pi) skills;
  config = (lib.evalModules {
    specialArgs = { pkgs = pkgs // { inherit pi; }; };
    modules = [
      ./home.nix
      {
        options.home = lib.mkOption { type = lib.types.lazyAttrsOf lib.types.anything; default = { }; };
        config.programs.pi.enable = true;
      }
    ];
  }).config.programs.pi;
  defaults = pkgs.writeText "pi-standalone-config.json" (
    builtins.toJSON { inherit (config) settings keybindings mcp; }
  );
in
(pkgs.writeShellApplication {
  name = "pi";
  passthru = { inherit (pi) plugins configSync modelsCatalog skills browserEnabled; };
  meta = pi.meta;
  text = ''
    agent_dir="''${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
    # Home Manager owns the settings, instructions, and skill links.
    if [ -e "$agent_dir/.home-manager" ]; then
      exec ${lib.getExe pi} "$@"
    fi
    ${lib.getExe pi.configSync} ${defaults} "$agent_dir"
    backup_dir=
    link_managed() {
      local source="$1" relative="$2" target="$agent_dir/$2"
      if [ -L "$target" ] && [ "$(readlink "$target")" = "$source" ]; then
        return
      fi
      if [ -e "$target" ] || [ -L "$target" ]; then
        if [ -z "$backup_dir" ]; then
          backup_dir=$(mktemp -d "$agent_dir/.dotfiles-backup.XXXXXXXX")
        fi
        mkdir -p "$(dirname "$backup_dir/$relative")"
        mv "$target" "$backup_dir/$relative"
      fi
      mkdir -p "$(dirname "$target")"
      ln -s "$source" "$target"
    }
    link_managed ${../../modules/home/agents/AGENTS.md} AGENTS.md
    link_managed ${pkgs.linkFarm "pi-skills" skills} skills
    link_managed ${config.managedHome}/.pi/agent/extensions/subagent/config.json extensions/subagent/config.json
    exec ${lib.getExe pi} "$@"
  '';
}).overrideAttrs
  (old: {
    buildCommand = old.buildCommand + ''
      mkdir -p $out/share/fish/vendor_completions.d
      ln -s ${pi}/share/fish/vendor_completions.d/pi.fish $out/share/fish/vendor_completions.d/pi.fish
    '';
  })
