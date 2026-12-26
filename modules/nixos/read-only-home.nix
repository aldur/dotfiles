# Use a persistent /home. Reboot to change the selected accounts.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  enabled = lib.filterAttrs (_: profile: profile.enable) config.aldur.readOnlyHome.users;
  normal = lib.filterAttrs (_: user: user.isNormalUser) config.users.users;
  accounts = builtins.intersectAttrs normal enabled;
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
    name: profile:
    let
      inherit (normal.${name}) home group;
      hasHomeManager = homes ? ${name};
      programs = homes.${name}.programs or { };
      fish = programs.fish.enable or false;
      gpg = programs.gpg.enable or false;
      cache = lib.unique profile.cache;
      runtime =
        lib.optional hasHomeManager ".ssh/agent"
        ++ lib.optional gpg ".cache/gnupg"
        ++ lib.optional (programs.direnv.enable or false) ".local/share/direnv";
      view = "${base}/view/${name}";
      original = "${disk}/${name}";
      # Fish replaces its history by rename. Keep the vendor search path read-only.
      state =
        lib.genAttrs profile.state (dir: dir)
        // lib.optionalAttrs fish { "${paths.fish}" = paths.fishData; };
      persistent = lib.mapAttrsToList (dir: src: bind "${original}/${src}" "${home}/${dir}" "rw") state;
      cached = map (dir: bind "/var/cache/managed-homes/${name}/${dir}" "${home}/${dir}" "rw") cache;
      writable = lib.attrNames state ++ cache ++ runtime;
      targets =
        writable
        ++ lib.optionals fish [
          ".config/fish"
          ".cache/fish/generated_completions"
          paths.fishData
        ]
        ++ lib.optional hasHomeManager ".local/share/nvim"
        ++ lib.optional (programs.aldur.lazyvim.enable or false) ".local/share/lazyvim/lazy";
      sourceDirs = directories (lib.attrValues state);
      sources = [ original ] ++ map (dir: "${original}/${dir}") sourceDirs;
      views = [ view ] ++ map (dir: "${view}/${dir}") (directories targets);
      prepare = [ "prepare-managed-homes.service" ];
      homeMount = bind view home "ro" // {
        after = prepare;
        requires = prepare;
      };
    in
    {
      inherit sources;
      check = lib.escapeShellArgs ([ name ] ++ map (dir: "${name}/${dir}") sourceDirs);
      # A colon applies permissions and ownership only to new directories.
      rules =
        map (path: "d ${path} :0700 :${name} :${group} -") (sources ++ views)
        # Clear only the dedicated cache directories. Keep the original home intact.
        ++ map (m: "D ${m.what} 0700 ${name} ${group} -") cached
        ++ lib.optional gpg "L ${view}/.gnupg/random_seed - - - - ${home}/.cache/gnupg/random_seed"
        ++ lib.optionals fish [
          "f ${original}/${paths.fishData}/fish_history :0600 :${name} :${group} -"
          "L ${view}/${paths.fishData}/fish_history - - - - ${home}/${paths.fish}/fish_history"
        ];
      mounts = [
        homeMount
      ]
      ++ persistent
      ++ cached
      ++ map (dir: bind "${view}/${dir}" "${home}/${dir}" "rw") runtime;
      # Only Home Manager needs write access to the view during activation.
      services = lib.optionalAttrs hasHomeManager {
        "home-manager-${name}".serviceConfig = {
          BindReadOnlyPaths = lib.optional gpg "${original}/.gnupg:/run/managed-home-gnupg";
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
  directoryList =
    description:
    lib.mkOption {
      inherit description;
      type = lib.types.listOf (lib.types.addCheck (lib.types.strMatching paths.statePattern) validState);
      default = [ ];
    };
  mounts = lib.concatMap (u: u.mounts) users;
in
{
  options.aldur.readOnlyHome.users = lib.mkOption {
    description = "Read-only homes for normal accounts. Home Manager adds application paths.";
    default = { };
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }: {
          options = {
            enable = lib.mkEnableOption "a read-only home for ${name}";
            state = directoryList "Writable directories in the original home.";
            cache = directoryList "Disk-backed cache directories to clear at boot.";
          };
          config = lib.mkIf (homes ? ${name}) (paths.managed lib (homes.${name}.programs or { }));
        }
      )
    );
  };

  config = lib.mkMerge [
    {
      system.switch.inhibitors.managedHomes = builtins.hashString "sha256" (builtins.toJSON mounts);
    }
    (lib.mkIf (enabled != { }) {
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
            name: builtins.hasAttr name accounts && normal.${name}.home == "/home/${name}"
          ) (lib.attrNames enabled);
          message = "Each read-only home must belong to a normal user under /home.";
        }
      ]
      ++ lib.concatMap (u: u.assertions) users;

      # Restrict the parent before the bind mount exposes the original homes.
      system.activationScripts.managedHomes = "${pkgs.coreutils}/bin/install -d -m0700 ${base}";
      systemd.mounts = [ originalHomes ] ++ mounts;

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
