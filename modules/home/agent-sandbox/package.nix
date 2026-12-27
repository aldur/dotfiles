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
  nixPackage ? pkgs.nix,
  python ? import ./python.nix { inherit pkgs; },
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
  sydbox = overrideUntilUpgrade {
    package = pkgs.sydbox;
    version = "3.60.0";
    note = "Review SegvGuard thread counting, the lookup fixtures and the builder checks. Run agent-sandbox.";
    replacement = pkgs.sydbox.overrideAttrs (old: {
      # Use tmpfs for deep paths on OverlayFS and non-UTF-8 names on normalized ZFS.
      patches = (old.patches or [ ]) ++ [ ./sydbox-lookup.patch ];
      postPatch = (old.postPatch or "") + ''
        # Count only the thread group leader. Keep the check if the lookup fails.
        substituteInPlace src/kernel/ptrace/event/exit.rs \
          --replace-fail 'if let Some(sig) = sig {' \
            'if let Some(sig) = sig.filter(|_| proc_tgid(pid).unwrap_or(pid) == pid) {'
      '';
      preCheck = (old.preCheck or "") + ''
        # These route tests require an IPv6 stack in the build namespace.
        if [[ ! -e /proc/net/if_inet6 ]]; then
          checkFlagsArray+=(--skip=fd::tests::test_route_src_{3,6,9})
        fi
        # The test writes 10001 bytes to a pipe before it starts the reader.
        if (( $(${pkgs.python3}/bin/python3 -c 'import fcntl, os; print(fcntl.fcntl(os.pipe()[0], fcntl.F_GETPIPE_SZ))') < 10001 )); then
          checkFlagsArray+=(--skip=mask::tests::test_proc_pid_status_18)
        fi
      '';
    });
  };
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
      ${lib.optionalString cfg.allowDocker "allow_docker=1"}
      ${lib.optionalString cfg.allowJournal "allow_journal=1"}
      ${lib.optionalString (!cfg.allowOutboundNetwork) "allow_outbound_network=0"}
      host_args+=(${lib.escapeShellArgs (map (name: "--allow-host=${name}") hosts)})
      profile_network=${lib.escapeShellArg cfg.network}
      ${lib.optionalString (cfg.stateKind != "") ''
        agent_args+=(--agent ${lib.escapeShellArgs [
          cfg.stateKind
          (if cfg.managedHome == null then "" else toString cfg.managedHome)
          cfg.stateDirEnv
        ]})
      ''}
      extra_read_only_paths+=(${lib.escapeShellArgs cfg.readOnlyPaths})
      extra_read_write_paths+=(${lib.escapeShellArgs cfg.readWritePaths})
      runtime_allowlist+=(${lib.escapeShellArgs cfg.runtimeAllowlist})
      dbus_talk+=(${lib.escapeShellArgs cfg.extraDbusTalk})
      extra_environment_allowlist+=(${lib.escapeShellArgs cfg.extraEnvironmentAllowlist})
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
    hostname_pattern='^${sandboxOptions.hostnamePattern}$'
    sandbox_shell=${lib.escapeShellArg "${if privateStore then pkgs.bashInteractive else pkgs.bash}/bin/bash"}
    sandbox_env=${lib.escapeShellArg "${pkgs.coreutils}/bin/env"}
    sandbox_python=${lib.escapeShellArg "${python}/bin/python3"}
    sandbox_nix=${lib.optionalString (nixPackage != null) "${nixPackage}/bin/nix"}
    sandbox_syd=${sydbox}/bin/syd
    sandbox_bwrap=${lib.escapeShellArg "${pkgs.bubblewrap}/bin/bwrap"}
    sandbox_pasta=${lib.escapeShellArg "${passt}/bin/pasta"}
    sandbox_nft=${pkgs.nftables}/bin/nft
    sandbox_network=${pkgs.replaceVars ./network.py { rejectPrivate = ../../shared/reject-private.nft; }}
    # Grants are mounted nodev, so a hidden file is an empty file, not /dev/null.
    sandbox_empty_file=${lib.escapeShellArg "${pkgs.emptyFile}"}
    sandbox_launcher=${pkgs.replaceVars ./launch.py {
      inherit (pkgs) coreutils;
      network = ./network.py;
      openai = lib.concatStringsSep " " openai;
      trustArgs = lib.optionalString (nixPackage != null && lib.versionOlder nixPackage.version "2.36")
        "--extra-experimental-features daemon-trust-override";
    }}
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
assert privateStore -> nixPackage != null;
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
