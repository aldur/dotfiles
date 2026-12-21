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
    mkdir -p "$agent_dir/skills"
    # Remove only the link from the previous standalone package.
    tavily="$agent_dir/skills/tavily-search"
    if [[ -L "$tavily" && "$(readlink "$tavily")" == ${builtins.storeDir}/*-tavily-skills-*/tavily-search ]]; then
      rm "$tavily"
    fi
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
      ln -s "$source" "$target"
    }
    link_managed ${../../modules/home/agents/AGENTS.md} AGENTS.md
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: source: ''
      link_managed ${source} ${lib.escapeShellArg "skills/${name}"}
    '') skills)}
    exec ${lib.getExe pi} "$@"
  '';
}).overrideAttrs (old: {
  buildCommand = old.buildCommand + ''
    mkdir -p $out/share/fish/vendor_completions.d
    ln -s ${pi}/share/fish/vendor_completions.d/pi.fish $out/share/fish/vendor_completions.d/pi.fish
  '';
})
