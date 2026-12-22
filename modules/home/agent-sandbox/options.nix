# Shared options for each agent profile.
{ lib, pkgs }:
let
  inherit (lib) mkOption types;
in
{
  cli =
    defaultProfile:
    let
      flags = {
        git-write = "Allow Git metadata writes for this launch (including hooks/config)";
        kvm = "Forward /dev/kvm for hardware-accelerated virtual machines";
        tun = "Forward /dev/net/tun for nested private networks";
        vsock = "Forward /dev/vhost-vsock for VM communication";
        gpu = "Forward /dev/dri/renderD128 and Vulkan driver manifests";
        docker = "Allow access to the current user's rootless Docker daemon";
        journal = "Allow read-only access to the host systemd journal";
      };
      options = {
        profile = "<NAME> Mount profile (default: ${defaultProfile})";
        network = "<MODE> Network mode: private or host (default: profile setting)";
        workspace = "<DIR> Writable workspace (default: launch directory)";
        "ro*" = "<PATH> Additional existing read-only file or directory";
        "rw*" = "<PATH> Additional existing writable file or directory";
        "env*" = "<NAME> Additional inherited environment variable (repeatable)";
        "hide*" = "<PATH> Existing file or directory to show empty (repeatable)";
      };
    in
    {
      inherit flags options;
      annotations = lib.concatStringsSep "\n" (
        lib.mapAttrsToList (name: description: "# @flag --${name} ${description}") flags
        ++ lib.mapAttrsToList (name: description: "# @option --${name} ${description}") options
      );
    };

  profile = {
    enable = mkOption {
      type = types.bool;
      default = pkgs.stdenv.hostPlatform.isLinux;
      description = ''
        On Linux, run the agent in `agent-sandbox`: bubblewrap with an empty
        root and a private home, /tmp and runtime directory. Bind system tools and
        selected configuration read-only, and the launch directory and
        the agent state read/write. Git metadata is protected.
        Other host paths, including /persist, are absent unless explicitly
        granted. The network is private by default. Writable workspaces and
        agent state remain persistent.
      '';
    };
    network = mkOption {
      type = types.enum [
        "private"
        "host"
      ];
      default = "private";
      description = ''
        Use a private network namespace with outbound access through pasta.
        Host loopback services and inbound ports are not forwarded. Outbound
        destinations are not restricted. Requires a usable /dev/net/tun.
        Use --network private|host to override this default. Never falls back
        to the host network when setup fails.
      '';
    };
    filesystem = {
      readOnlyPaths = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "~/Documents/reference" ];
        description = ''
          Additional existing files or directories to expose read-only.
          Use absolute paths or ~/ for the invoking user's home; these are
          strings, not Nix path literals, so their contents stay out of the
          Nix store. Read-only mounts are applied after writable mounts.
          The agent-sandbox command applies these paths with the matching
          --profile; it also accepts repeated --ro PATH.
        '';
      };
      readWritePaths = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "~/Work/shared-library" ];
        description = ''
          Additional existing files or directories to expose read/write,
          beyond the launch directory and the selected agent's state.
          Use absolute paths or ~/. Changes affect the host directly.
          Repository metadata protections still apply. Use --git-write for an
          explicit per-launch Git metadata exception; --rw cannot override it.
          The agent-sandbox command applies these paths with the matching
          --profile; it also accepts repeated --rw PATH and --workspace DIR
          to replace the default launch directory.
          Missing paths and broad grants such as / or the whole home fail
          at launch. Paths are never expanded with eval.
        '';
      };
    };
    allowNixDaemon = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Expose the host Nix daemon socket, when present, so builds work with
        the read-only store. The daemon authorizes requests as the invoking
        user; this grants service access, not just access to a file. Disable
        it to omit this socket. Do not use a trusted Nix user for confinement.
      '';
    };
    allowJournal = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Expose /var/log/journal, /run/log/journal and /etc/machine-id read-only
        when present, so journalctl can read host system and user logs.
        Host file permissions still apply. Journal and system bus sockets
        remain hidden. The agent-sandbox command also accepts --journal for
        one launch.
      '';
    };
    allowDocker = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Expose a rootless Docker socket and set DOCKER_HOST inside the sandbox.
        Use DOCKER_HOST when set, otherwise $XDG_RUNTIME_DIR/docker.sock.
        Only local Unix sockets are supported. The socket and daemon must
        belong to the current non-root user, and the daemon must report
        rootless mode. Missing sockets and rootful daemons stop the launch.
        Rootless Docker can access host files with the host user's permissions,
        beyond the workspace.
        The agent-sandbox command also accepts --docker to enable this for one
        launch.
      '';
    };
    extraEnvironmentAllowlist = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "OPENAI_API_KEY" ];
      description = ''
        Additional environment variable names to inherit in this agent's
        profile. Only tools, terminal and locale settings are inherited by
        default. Values come from the launch environment, never the Nix store.
        The agent-sandbox command also accepts repeated --env NAME. Sandbox
        home, temporary and runtime locations always take precedence over
        inherited values.
      '';
    };
    extraRuntimeDirAllowlist = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [
        "docker.sock"
        "podman/podman.sock"
      ];
      description = ''
        Entries under $XDG_RUNTIME_DIR to bind into the sandbox (path
        relative to $XDG_RUNTIME_DIR). Declare host-specific sockets or dirs
        that the agent needs.

        Be careful: some entries will allow sandbox escape.
      '';
    };
    extraDbusTalk = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "org.freedesktop.Notifications" ];
      description = ''
        Additional bus names the sandboxed agent is allowed to TALK to
        via the session bus, on top of the always-on org.freedesktop.DBus
        (which is required for any client's initial Hello() handshake).
      '';
    };
  };
}
