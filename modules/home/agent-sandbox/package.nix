# An explicit filesystem allowlist for the coding agents. The shell helper
# assembles these groups into an empty root, then adds the selected workspace.
# Writable workspaces and agent state are persistent; this is not a rollback
# mechanism.
{ pkgs, lib }:
let sandboxOptions = import ./options.nix { inherit lib pkgs; }; in
{
  profiles ? { },
  enableDbus ? true,
  network ? sandboxOptions.profile.network.default,
  privateStore ? false,
  allowOutboundNetwork ? true,

  # Apple containers default to locked /proc. They cannot mount fresh procfs in a
  # user namespace (essentially, what bubblewrap does), so this flag is required
  # to keep locked `proc` and still use _some_ of the sandbox (e.g., read-only
  # `git`).
  #
  # WARN: this breaks confidentiality, only enable it in containers.
  #
  # NOTE: Kernel 7.0 and further enable a different way of mounting procfs, which
  # might be compatible. Revisit this once the Kata kernel used by default in
  # Apple containers is bumped.
  dangerouslyInheritProc ? false,
}:
let
  overrideUntilUpgrade = import ../../../utils/override-until-upgrade.nix;
  passt = overrideUntilUpgrade {
    package = pkgs.passt;
    note = "Remove the UDP port fallback override and run agent-sandbox-network.";
    replacement = pkgs.passt.overrideAttrs (final: _: {
      version = "2026_12_04.a39d958";
      src = pkgs.fetchurl {
        url = "https://passt.top/passt/snapshot/passt-${final.version}.tar.gz";
        hash = "sha256-Pf0lI0TXGVvZJOsClZ3wAvbmQ0xLIQpvQ7kzDL7Bh8c=";
      };
    });
  };
  python = import ./python.nix { inherit pkgs; };
  seccompFilter =
    pkgs.runCommandCC "agent-sandbox-seccomp.bpf"
      {
        buildInputs = [ pkgs.libseccomp ];
      }
      ''
        $CC -Wall -Wextra -Werror ${./seccomp.c} -lseccomp -o generate-filter
        ./generate-filter > "$out"
      '';

  openai = [ "api.openai.com" "chatgpt.com" "auth.openai.com" ];
  anthropic = "api.anthropic.com";
  providers = {
    codex = openai;
    claude = [ anthropic "platform.claude.com" "console.anthropic.com" ];
    pi = openai ++ [ anthropic ];
  };
  development = [ "cache.nixos.org" "github.com" "codeload.github.com" ];

  defaultProfile = {
    allowedHosts = null;
    runtimeAllowlist = [ ];
    extraDbusTalk = [ ];
    readOnlyPaths = [ ];
    readWritePaths = [ ];
    managedHome = null;
    stateDirEnv = "";
    stateKind = "";
    allowDocker = false;
    allowJournal = false;
    inherit network;
    # Offline containers need only loopback and explicitly mounted sockets.
    inherit allowOutboundNetwork;
    extraEnvironmentAllowlist = [ ];
  };

  renderProfile =
    profile:
    let
      cfg = defaultProfile // profile;
      hosts = if cfg.allowedHosts == null
        then (providers.${cfg.stateKind} or [ ]) ++ development
        else cfg.allowedHosts;
    in
    ''
      allow_docker=${if cfg.allowDocker then "1" else "0"}
      allow_journal=${if cfg.allowJournal then "1" else "0"}
      host_args=(${lib.escapeShellArgs (map (name: "--allow-host=${name}") hosts)})
      network_mode=${lib.escapeShellArg cfg.network}
      allow_outbound_network=${if cfg.allowOutboundNetwork then "1" else "0"}
      agent_state_dir_env=${lib.escapeShellArg cfg.stateDirEnv}
      managed_home_args=(${lib.optionalString (cfg.managedHome != null) "--managed-home ${lib.escapeShellArg cfg.managedHome}"})
      agent_state_kind=${lib.escapeShellArg cfg.stateKind}
      extra_read_only_paths=(${lib.escapeShellArgs cfg.readOnlyPaths})
      extra_read_write_paths=(${lib.escapeShellArgs cfg.readWritePaths})
      runtime_allowlist=(${lib.escapeShellArgs cfg.runtimeAllowlist})
      dbus_talk=(${lib.escapeShellArgs cfg.extraDbusTalk})
      extra_environment_allowlist=(${lib.escapeShellArgs cfg.extraEnvironmentAllowlist})
    '';

  # These are optional across hosts. Never include /etc, /run, /nix or
  # /home wholesale: they contain state and sockets as well as tools.
  systemReadOnlyPaths = if privateStore then [
    "/etc/passwd"
    "/etc/group"
    "/etc/hosts"
    "/etc/resolv.conf"
    "/etc/nsswitch.conf"
    "/etc/services"
    "/etc/protocols"
  ] else [
    "/run/current-system/sw"
    "/nix/var/nix/profiles/default"
    "/lib"
    "/lib64"
    "/etc/passwd"
    "/etc/group"
    "/etc/nsswitch.conf"
    "/etc/hosts"
    "/etc/resolv.conf"
    "/etc/services"
    "/etc/protocols"
    "/etc/localtime"
    "/etc/ssl/certs"
    # NixOS certificate entries point here before reaching /nix/store.
    "/etc/static/ssl/certs"
    "/etc/nix/registry.json"
    "/etc/direnv"
  ];

  userReadOnlyPaths = if privateStore then [ ] else [
    "~/.nix-profile"
    "~/.local/state/nix/profiles/profile"
    "~/.local/bin"
    "~/.config/git"
    "~/.gitconfig"
    "~/.config/fish"
    "~/.config/direnv"
    "~/.config/go/telemetry/mode"
  ];

  cli = sandboxOptions.cli "generic tools, no agent state";
  shellConfig = ''
    sandbox_name=agent-sandbox
    sandbox_shell=${lib.escapeShellArg "${if privateStore then pkgs.bashInteractive else pkgs.bash}/bin/bash"}
    sandbox_env=${lib.escapeShellArg "${pkgs.coreutils}/bin/env"}
    sandbox_python=${lib.escapeShellArg "${python}/bin/python3"}
    sandbox_nix=${pkgs.nix}/bin/nix
    sandbox_syd=${pkgs.sydbox}/bin/syd
    sandbox_bwrap=${lib.escapeShellArg "${pkgs.bubblewrap}/bin/bwrap"}
    sandbox_pasta=${lib.escapeShellArg "${passt}/bin/pasta"}
    sandbox_nft=${pkgs.nftables}/bin/nft
    sandbox_network=${pkgs.replaceVars ./network.py { rejectPrivate = ../../shared/reject-private.nft; }}
    # Grants are mounted nodev, so a hidden file is an empty file, not /dev/null.
    sandbox_empty_file=${lib.escapeShellArg "${pkgs.emptyFile}"}
    sandbox_launcher=${./launch.py}
    seccomp_filter=${lib.escapeShellArg "${seccompFilter}"}
    private_store=${if privateStore then "1" else "0"}
    enable_dbus=${if enableDbus then "1" else "0"}
    dangerously_inherit_proc=${if dangerouslyInheritProc then "1" else "0"}

    system_read_only_paths=(${lib.escapeShellArgs systemReadOnlyPaths})
    user_read_only_paths=(${lib.escapeShellArgs userReadOnlyPaths})

    select_profile() {
      case "$1" in
        default)
          ${renderProfile { }}
          ;;
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (name: profile: ''
            ${lib.escapeShellArg name})
              ${renderProfile profile}
              ;;
          '') profiles
        )}
        *) die "unknown sandbox profile: $1" ;;
      esac
    }
  '';
in
assert !(profiles ? default);
assert lib.assertMsg (lib.versionAtLeast pkgs.bubblewrap.version "0.12.0")
  "agent-sandbox requires Bubblewrap >= 0.12.0 (CVE-2026-87766)";
(pkgs.writeArgcApplication {
  name = "agent-sandbox";
  # Paths containing ~/ are literal data; expand_path handles them at launch.
  excludeShellChecks = [ "SC2088" ];
  runtimeInputs = [
    pkgs.bubblewrap
    pkgs.coreutils
  ]
  ++ lib.optional enableDbus pkgs.xdg-dbus-proxy;
  meta = {
    description = "Run commands with an explicit filesystem and socket allowlist";
    platforms = lib.platforms.linux;
  };
  text =
    lib.replaceStrings
      [ "# @sandbox-options@" "# @sandbox-configuration@" ]
      [ cli.annotations shellConfig ]
      (builtins.readFile ./agent-sandbox.sh);
}).overrideAttrs { disallowedReferences = [ pkgs.passt ]; }
