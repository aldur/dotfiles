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
  base = "/run/managed-homes";
  disk = "${base}/disk";
  homes = config.home-manager.users or { };
  paths = import ../shared/preservation-paths.nix;
  withParents = path: lib.optionals (path != ".") (withParents (builtins.dirOf path) ++ [ path ]);
  directories = dirs: lib.unique (lib.concatMap withParents dirs);
  overlaps = a: b: lib.hasPrefix "${a}/" "${b}/" || lib.hasPrefix "${b}/" "${a}/";
  validState =
    path:
    !(lib.any (part: part == "." || part == "..") (lib.splitString "/" path))
    && !(lib.any (overlaps path) paths.protected);
  bind = what: where: mode: {
    inherit what where;
    options = "bind,${mode},nosuid,nodev,private";
    requiredBy = [ "local-fs.target" ];
    before = [ "local-fs.target" ];
  };

  # A non-recursive bind keeps the original directories available for rollback.
  originalHomes = bind "/home" disk "rw" // {
    unitConfig.RequiresMountsFor = "/home";
  };
  users = lib.mapAttrsToList (
    name: user:
    let
      inherit (cfg.users.${name}) interactive fishHistory;
      temporary = lib.unique cfg.users.${name}.temporary;
      cache = lib.unique cfg.users.${name}.cache;
      inherit (user) home group;
      programs = homes.${name}.programs or { };
      view = "${base}/view/${name}";
      original = "${disk}/${name}";
      # Fish replaces its history by rename. Keep the vendor search path read-only.
      state =
        lib.genAttrs cfg.users.${name}.state (dir: dir)
        // lib.optionalAttrs fishHistory { "${paths.fish}" = paths.fishData; };
      persistent = lib.mapAttrsToList (dir: src: bind "${original}/${src}" "${home}/${dir}" "rw") state;
      cached = map (dir: bind "/var/cache/managed-homes/${name}/${dir}" "${home}/${dir}" "rw") cache;
      writable = lib.attrNames state ++ cache ++ temporary;
      targets =
        writable
        ++ lib.optionals fishHistory [
          ".config/fish"
          ".cache/fish/generated_completions"
          paths.fishData
        ]
        ++ lib.optional interactive ".local/share/nvim"
        ++ lib.optional (
          interactive && (programs.aldur.lazyvim.enable or false)
        ) ".local/share/lazyvim/lazy";
      sources = [ original ] ++ map (dir: "${original}/${dir}") (directories (lib.attrValues state));
      views = [ view ] ++ map (dir: "${view}/${dir}") (directories targets);
      prepare = [ "prepare-managed-homes.service" ];
      homeMount = bind view home "ro" // {
        after = prepare;
        requires = prepare;
      };
    in
    {
      inherit sources;
      check = lib.escapeShellArgs ([ name ] ++ map (lib.removePrefix "${disk}/") sources);
      # A colon applies permissions and ownership only to new directories.
      rules =
        map (path: "d ${path} :0700 :${name} :${group} -") (sources ++ views)
        # Clear only the dedicated cache directories. Keep the original home intact.
        ++ map (m: "D ${m.what} 0700 ${name} ${group} -") cached
        ++ lib.optional (
          interactive && (programs.gpg.enable or false)
        ) "L ${view}/.gnupg/random_seed - - - - ${home}/.cache/gnupg/random_seed"
        ++ lib.optionals fishHistory [
          "f ${original}/${paths.fishData}/fish_history :0600 :${name} :${group} -"
          "L ${view}/${paths.fishData}/fish_history - - - - ${home}/${paths.fish}/fish_history"
        ];
      mounts = [
        homeMount
      ]
      ++ persistent
      ++ cached
      ++ map (dir: bind "${view}/${dir}" "${home}/${dir}" "rw") temporary;
      # Only Home Manager needs write access to the view during activation.
      services = lib.optionalAttrs (homes ? ${name}) {
        "home-manager-${name}".serviceConfig = {
          BindReadOnlyPaths = lib.optional (
            interactive && (programs.gpg.enable or false)
          ) "${original}/.gnupg:/run/managed-home-gnupg";
          BindPaths = [
            "${view}:${home}"
          ]
          ++ map (m: "${m.what}:${m.where}") (persistent ++ cached);
        };
      };
      assertions = [
        {
          assertion = lib.all (dir: lib.count (overlaps dir) writable == 1) writable;
          message = "Writable directories for ${name} must not overlap.";
        }
        {
          assertion = lib.all (
            store:
            let
              other = store.users.${name} or null;
            in
            other == null || (other.files == [ ] && other.directories == [ ])
          ) (lib.attrValues (config.preservation.preserveAt or { }));
          message = "Remove other user preservation rules for ${name}.";
        }
      ];
    }
  ) accounts;

  preflight = pkgs.writeShellApplication {
    name = "check-managed-homes";
    runtimeInputs = [ pkgs.util-linux ];
    text =
      builtins.readFile ./check-managed-homes.sh
      + lib.concatMapStrings (u: "check_home ${u.check}\n") users;
  };
  rules = pkgs.writeText "managed-homes.conf" (lib.concatLines (lib.concatMap (u: u.rules) users));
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
            cache = lib.mkOption {
              type = lib.types.listOf relative;
              default = [ ];
              description = "Disk-backed cache directories to clear at boot.";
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
              description = "Small runtime directories in /run. Clear at boot.";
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
            cache = [
              ".cache/nix"
              ".cache/nvim"
            ]
            ++ lib.optionals lazyvim [
              ".cache/lazyvim"
              ".cache/wiki.vim"
            ];
            temporary = [
              ".ssh/agent"
            ]
            ++ lib.optional (programs.gpg.enable or false) ".cache/gnupg"
            ++ lib.optional (programs.direnv.enable or false) ".local/share/direnv";
          };
        }
      )
    );
  };

  config = lib.mkMerge [
    {
      system.switch.inhibitors.managedHomes = builtins.hashString "sha256" (builtins.toJSON cfg.users);
    }
    (lib.mkIf (cfg.users != { }) {
      system.systemBuilderCommands = ''
        ln -s ${lib.getExe preflight} "$out/check-managed-homes"
      '';
      # Older generations do not have a switch inhibitor.
      system.preSwitchChecks.managedHomes = ''
        if [[ $2 == boot ]]; then
          ${lib.getExe preflight} || exit 1
        elif ! ${pkgs.util-linux}/bin/mountpoint -q ${disk}; then
          echo "Use nixos-rebuild boot and reboot to enable managed homes." >&2
          exit 1
        fi
      '';

      assertions = [
        {
          assertion = lib.all (
            name: builtins.hasAttr name accounts && accounts.${name}.home == "/home/${name}"
          ) (lib.attrNames cfg.users);
          message = "Each read-only home must belong to a normal user under /home.";
        }
      ]
      ++ lib.concatMap (u: u.assertions) users;

      # Restrict the parent before the bind mount exposes the original homes.
      system.activationScripts.managedHomes = "${pkgs.coreutils}/bin/install -d -m0700 ${base}";
      systemd.mounts = [ originalHomes ] ++ lib.concatMap (u: u.mounts) users;

      systemd.services = lib.mergeAttrsList (map (u: u.services) users) // {
        prepare-managed-homes = {
          restartIfChanged = false;
          unitConfig = {
            DefaultDependencies = false;
            RequiresMountsFor = disk;
            # tmpfiles can skip a symlink and still report success.
            AssertPathIsSymbolicLink = map (path: "!${path}") (lib.concatMap (u: u.sources) users);
          };
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            CacheDirectory = "managed-homes";
            CacheDirectoryMode = "0700";
            ExecStart = "${config.systemd.package}/bin/systemd-tmpfiles --remove --create ${rules}";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ReadWritePaths = [ base ];
            ProtectHome = true;
            PrivateDevices = true;
            RestrictAddressFamilies = [ "AF_UNIX" ];
            CapabilityBoundingSet = [
              "CAP_CHOWN"
              "CAP_DAC_OVERRIDE"
              "CAP_FOWNER"
            ];
          };
        };
      };
    })
  ];
}
