# Use a persistent /home. Reboot to change the selected accounts.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.aldur.readOnlyHome;
  normal = lib.filterAttrs (_: user: user.isNormalUser) config.users.users;
  accounts = builtins.intersectAttrs cfg.users normal;
  users = lib.attrValues accounts;
  base = "/run/managed-homes";
  root = "${base}/view";
  disk = "${base}/disk";
  homes = config.home-manager.users or { };
  paths = import ../shared/preservation-paths.nix;
  policy = user: cfg.users.${user.name};
  state = user: lib.unique ((policy user).state ++ lib.optional (policy user).fishHistory paths.fish);
  temporary = user: lib.unique (policy user).temporary;
  writable = user: state user ++ temporary user;
  withParents = path: lib.optionals (path != ".") ([ path ] ++ withParents (builtins.dirOf path));
  overlaps = a: b: lib.hasPrefix "${a}/" "${b}/" || lib.hasPrefix "${b}/" "${a}/";
  validState =
    path:
    !(lib.any (part: part == "." || part == "..") (lib.splitString "/" path))
    && !(lib.any (overlaps path) paths.protected);
  # Fish replaces its history by rename. Present its old data directory
  # outside the vendor configuration search path.
  source = user: dir:
    "${disk}/${user.name}/" + (if (policy user).fishHistory && dir == paths.fish then paths.fishData else dir);
  bind = what: where: mode: {
    inherit what where;
    options = "bind,${mode},nosuid,nodev,private";
    requiredBy = [ "local-fs.target" ];
    before = [ "local-fs.target" ];
  };

  # The mount targets must exist before the normal tmpfiles pass.
  skeleton = pkgs.writeText "managed-homes.conf" (
    lib.concatStringsSep "\n" (
      [ "d ${base} 0700 root root -" "d ${root} 0700 root root -" ]
      ++ lib.concatMap (
        user:
        let
          home = "${root}/${user.name}";
          fish = lib.optionals (policy user).fishHistory [
            ".config/fish"
            ".cache/fish/generated_completions"
            paths.fishData
          ];
          # Neovim checks this directory at startup. Keep plugin paths read-only.
          data = lib.optionals (policy user).interactive (
            [ ".local/share/nvim" ]
            ++ lib.optional (homes.${user.name}.programs.aldur.lazyvim.enable or false
            ) ".local/share/lazyvim/lazy"
          );
          dirs = lib.concatMap withParents (fish ++ data ++ writable user);
        in
        [ "d ${home} 0700 ${user.name} ${user.group} -" ]
        ++ lib.mapAttrsToList (dir: mode: "d ${home}/${dir} ${mode} ${user.name} ${user.group} -") (
          lib.genAttrs dirs (_: "0755") // lib.genAttrs (writable user) (_: "0700")
        )
        ++ lib.optional (policy user).fishHistory "L ${home}/${paths.fishData}/fish_history - - - - ${user.home}/${paths.fish}/fish_history"
      ) users
    )
  );
  relative = lib.types.addCheck (lib.types.strMatching paths.statePattern) validState;
in
{
  options.aldur.readOnlyHome.users = lib.mkOption {
    description = "Only the listed normal accounts get a read-only home.";
    default = { };
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        let
          programs = homes.${name}.programs or { };
          lazyvim = programs.aldur.lazyvim.enable or false;
        in
        {
          options = {
            interactive = lib.mkEnableOption "shell, editor and enabled Home Manager application state";
            state = lib.mkOption {
              type = lib.types.listOf relative;
              default = [ ];
              description = "Writable directories to keep across reboots, relative to the home.";
            };
            temporary = lib.mkOption {
              type = lib.types.listOf (
                lib.types.either relative (
                  lib.types.enum [
                    ".local/share/direnv"
                    ".ssh/agent"
                  ]
                )
              );
              default = [ ];
              description = "Writable directories to clear at boot.";
            };
            fishHistory = lib.mkEnableOption "persistent Fish history in a separate state directory";
          };
          config = lib.mkIf config.interactive {
            fishHistory = lib.mkDefault true;
            state = [
              ".local/state/nvim"
              ".local/state/nix"
            ]
            ++ lib.optionals lazyvim paths.lazyvim
            ++ lib.optional (programs.gpg.enable or false) ".gnupg/private-keys-v1.d"
            ++ lib.optional (programs.lazygit.enable or false) ".local/state/lazygit"
            ++ lib.optional (programs.aldur.secrets.enable or false) ".local/state/gh-token"
            ++ lib.optional (programs.atuin.enable or false) ".local/share/atuin"
            ++ lib.optional (programs.zoxide.enable or false) ".local/share/zoxide"
            ++ lib.optionals (programs.aldur.claude-code.enable or false) [
              ".claude/.sandbox-auth"
              ".claude/projects"
              ".claude/sessions"
            ]
            ++ lib.optionals (programs.pi.enable or false) [
              ".pi/agent/.sandbox-auth"
              ".pi/agent/sessions"
            ]
            ++ lib.optionals (programs.aldur.codex.enable or false) [
              ".codex/.sandbox-auth"
              ".codex/sessions"
              ".codex/archived_sessions"
            ];
            temporary = [
              ".ssh/agent"
              ".cache/nix"
              ".cache/nvim"
            ]
            ++ lib.optionals lazyvim [
              ".cache/lazyvim"
              ".cache/wiki.vim"
            ]
            ++ lib.optional (programs.direnv.enable or false) ".local/share/direnv";
          };
        }
      )
    );
  };

  config = lib.mkIf (cfg.users != { }) {
    assertions = [
      {
        assertion = lib.all (name: builtins.hasAttr name accounts && accounts.${name}.home == "/home/${name}") (lib.attrNames cfg.users);
        message = "Each read-only home must belong to a normal user under /home.";
      }
    ] ++ lib.concatMap (user:
      let dirs = writable user; in [
        {
          assertion = lib.all (dir: lib.count (overlaps dir) dirs == 1) dirs;
          message = "Writable directories for ${user.name} must not overlap.";
        }
        {
          assertion = lib.all (store:
            let other = store.users.${user.name} or null;
            in other == null || (other.files == [ ] && other.directories == [ ])
          ) (lib.attrValues (config.preservation.preserveAt or { }));
          message = "Remove other user preservation rules for ${user.name}.";
        }
      ]
    ) users;

    system.activationScripts.managedHomes = lib.stringAfter [ "users" "specialfs" ] ''
      ${config.systemd.package}/bin/systemd-tmpfiles --create ${skeleton}
    '';

    # A non-recursive bind keeps the original directories visible to root
    # after the read-only mounts cover them.
    systemd.mounts = [ (bind "/home" disk "rw") ] ++ lib.concatMap (user:
      let
        view = "${root}/${user.name}";
        prepare = [ "prepare-managed-homes.service" ];
      in [
        ((bind view user.home "ro") // { after = prepare; requires = prepare; })
      ]
      ++ map (dir: bind (source user dir) "${user.home}/${dir}" "rw") (state user)
      ++ map (dir: bind "${view}/${dir}" "${user.home}/${dir}" "rw") (temporary user)
    ) users;

    systemd.services = { prepare-managed-homes = {
      unitConfig = {
        DefaultDependencies = false;
        RequiresMountsFor = disk;
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = [ "CAP_CHOWN" "CAP_DAC_OVERRIDE" "CAP_FOWNER" ];
      };
      # Check each component before root creates a directory. Keep existing modes.
      script = lib.concatMapStrings (user:
        let
          dirs = lib.unique (lib.concatMap (dir: lib.reverseList (withParents (lib.removePrefix "${disk}/" (source user dir)))) (state user));
        in ''
          for path in ${lib.escapeShellArgs (map (dir: "${disk}/${dir}") (lib.unique ([ user.name ] ++ dirs)))}; do
            if [ -L "$path" ]; then
              echo "Refusing symbolic link $path" >&2
              exit 1
            fi
            if [ ! -e "$path" ]; then
              install -d -m 0700 -o ${user.name} -g ${user.group} "$path"
            fi
            test -d "$path"
          done
        '') users;
    };

    # Give only Home Manager a writable view during activation.
    } // lib.mapAttrs' (
      name: user:
      lib.nameValuePair "home-manager-${name}" {
        serviceConfig.BindPaths = [
          "${root}/${name}:${user.home}"
        ]
        ++ map (dir: "${source user dir}:${user.home}/${dir}") (state user);
      }
    ) (lib.filterAttrs (name: _: builtins.hasAttr name homes) accounts);

    systemd.tmpfiles.rules = map (
      user: "f ${user.home}/${paths.fish}/fish_history 0600 ${user.name} ${user.group} -"
    ) (lib.filter (user: (policy user).fishHistory) users);
  };
}
