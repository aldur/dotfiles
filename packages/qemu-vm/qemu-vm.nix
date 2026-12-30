{
  pkgs,
  inputs,
  # Configurable defaults
  defaultVmDir ? "$HOME/.local/share/qemu-vm",
  defaultMemory ? 1024 * 16,
  defaultCores ? 8,
  defaultDiskSize ? 64,
  # Discard disk writes at exit unless `--persistent` is given.
  defaultEphemeral ? false,
  # Share the clipboard with the guest unless `--no-clipboard` is given.
  # The guest must run spice-vdagent (services.spice-vdagentd).
  defaultClipboard ? false,
  qemuModule ? ../../base_hosts/qemu/qemu.nix,
  # Appliances can reuse the launcher without the development configuration.
  baseModules ? [ inputs.self.nixosModules.default ],
  # LZ4 EROFS compression requires CONFIG_EROFS_FS_ZIP in the guest kernel.
  compressStoreImage ? false,
  ...
}:

let
  inherit (inputs) self nixpkgs;
  inherit (nixpkgs) lib;

  # Determine target system based on host
  targetSystem = if pkgs.stdenv.hostPlatform.isAarch64 then "aarch64-linux" else "x86_64-linux";

  # Build the qemu NixOS configuration with proper VM settings
  qemuNixos = nixpkgs.lib.nixosSystem {
    system = targetSystem;
    specialArgs = {
      inputs = inputs // {
        inherit self;
      };
    };
    modules = baseModules ++ [
      qemuModule
      (
        {
          config,
          modulesPath,
          lib,
          options,
          ...
        }:
        {
          virtualisation = {
            diskSize = defaultDiskSize * 1024;
            cores = defaultCores;
            memorySize = defaultMemory;
            writableStoreUseTmpfs = false;
            useBootLoader = false;

            # Build for the host system
            qemu.package = pkgs.qemu;
            host.pkgs = pkgs;
          };
        }
      )
    ];
  };

  targetHostname = qemuNixos.config.networking.hostName;

  # Cross-platform QEMU binary selection (includes machine flags)
  # qemu-common uses stdenv.hostPlatform as the *guest* system, so we
  # must pass the Linux (target) stdenv, not the host's (may be darwin).
  guestPkgs = import nixpkgs { system = targetSystem; };
  qemu-common = import "${nixpkgs}/nixos/lib/qemu-common.nix" {
    inherit (nixpkgs) lib;
    inherit (guestPkgs) stdenv;
  };
  # forceAccel: no TCG fallback. Without it, a broken hypervisor makes
  # QEMU emulate the whole CPU in C, with a larger attack surface, and
  # says nothing.
  qemuBinary = qemu-common.qemuBinaryWith {
    qemuPkg = pkgs.qemu;
    forceAccel = true;
  };
  serialDevice = qemu-common.qemuSerialDevice;
  # The store paths each sandboxed process may read: its own closure.
  qemuClosure = pkgs.closureInfo { rootPaths = [ pkgs.qemu ]; };
  gvproxyClosure = pkgs.closureInfo { rootPaths = [ pkgs.gvproxy ]; };
  # The two files QEMU boots. `toplevel/kernel` is a symlink to the first.
  kernelImage = "${qemuNixos.config.boot.kernelPackages.kernel}/${qemuNixos.config.system.boot.loader.kernelFile}";
  isLinuxHost = pkgs.stdenv.hostPlatform.isLinux;

  # Paths from the NixOS configuration for direct kernel boot
  inherit (qemuNixos.config.system.build) toplevel;
  inherit (qemuNixos.config.virtualisation.directBoot) initrd;

  # Pre-build the Nix store EROFS image at build time instead of regenerating
  # it on every VM startup. This mirrors the pipeline from NixOS's qemu-vm.nix
  # but runs once during `nix build` rather than on every `qemu-vm` invocation.
  regInfo = pkgs.closureInfo {
    rootPaths = qemuNixos.config.virtualisation.additionalPaths;
  };

  nixStoreImage = import ../../utils/qemu-store-image.nix {
    inherit pkgs toplevel regInfo;
    compress = compressStoreImage;
  };

  # The launcher, as a function of what it boots. The package boots the
  # NixOS kernel from the closure; the sandbox check boots a live ISO
  # through the very same script, so it needs no Linux build.
  mkLauncher =
    {
      name ? "qemu-vm",
      # The `# -- Boot --` block of the QEMU command line.
      bootArgs,
      # The files that boot reads, for the QEMU sandbox.
      bootFiles,
      # The default of `--store-image`.
      storeImage,
      passthru ? { },
      excludeShellChecks ? [ ],
    }:
    let
      extraPassthru = passthru;
    in
    pkgs.writeArgcApplication rec {
      inherit name excludeShellChecks;
      passthru = extraPassthru // {
        launcherText = text;
      };
      runtimeInputs = with pkgs; [
        qemu
        gvproxy
        coreutils
        e2fsprogs
      ];
      text =
        ''
          # @describe Spawn a NixOS VM
          # @option -d --dir <DIR> VM disk location [default: ${defaultVmDir}]
          # @option -p --port* <PORT> Forward guest port to host (GUEST_PORT[:HOST_PORT])
          # @option -m --memory <SIZE> Memory size in MB [default: ${toString defaultMemory}]
          # @option --cores <N> Number of CPU cores [default: ${toString defaultCores}]
          # @option --disk-size <SIZE> Disk size in GB [default: ${toString defaultDiskSize}]
          # @option --store-image <PATH> Path to pre-built Nix store image [default: built-in]
          # @flag -v --verbose Verbose output
          # @flag --clean Remove existing VM state
          # @option -f --file* <NAME=PATH> Expose a host file to the guest as /run/qemu-vm-files/NAME
          # @flag --ephemeral Do not write to the VM disk${if defaultEphemeral then " (default)" else ""}
          # @flag --persistent Write to the VM disk${if defaultEphemeral then "" else " (default)"}
          # @flag --show-boot Show boot console messages
          # @flag --gui Open a graphical display (virtio-gpu, keyboard, tablet)
          # @flag --clipboard Share the clipboard with the guest${
            if defaultClipboard then " (default)" else ""
          }
          # @flag --no-clipboard Do not share the clipboard${if defaultClipboard then "" else " (default)"}
          # @flag --no-network No network device and no gvproxy
          ${
            if isLinuxHost then
              ""
            else
              "# @flag --no-sandbox Do not confine QEMU and gvproxy with sandbox-exec"
          }
          EPHEMERAL=${if defaultEphemeral then "1" else "0"}
          CLIPBOARD=${if defaultClipboard then "1" else "0"}
          SANDBOX=${if isLinuxHost then "0" else "1"}
          DEFAULT_DIR="${defaultVmDir}"
          DEFAULT_MEMORY=${toString defaultMemory}
          DEFAULT_CORES=${toString defaultCores}
          DEFAULT_DISK_SIZE=${toString defaultDiskSize}
          DEFAULT_STORE=${lib.escapeShellArg storeImage}
          VM_NAME=${lib.escapeShellArg targetHostname}
          DISPLAY_DRIVER=${if isLinuxHost then "gtk" else "cocoa"}
          read -r -a QEMU <<< ${lib.escapeShellArg qemuBinary}
          QEMU_CLOSURE=${qemuClosure}
          GVPROXY=${pkgs.gvproxy}/bin/gvproxy
          GVPROXY_CLOSURE=${gvproxyClosure}
          BOOT_FILES=(${lib.escapeShellArgs bootFiles})
          SECCOMP=(${lib.optionalString isLinuxHost ''
            -sandbox "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny"
          ''})

          add_boot_args() {
            QEMU_ARGS+=(
              ${bootArgs}
            )
          }
        ''
        + builtins.readFile ./sandbox.sh
        + builtins.readFile ./launcher.sh;
    };

  # The stock boot: the NixOS kernel and initrd straight from the closure.
  directBoot = {
    bootArgs = ''
      # Direct kernel boot from the Nix closure (no bootloader, no env var overrides)
      -kernel ${toplevel}/kernel
      -initrd ${initrd}
      -append "$(cat ${toplevel}/kernel-params) init=${toplevel}/init regInfo=${regInfo}/registration console=${serialDevice},115200n8 $EXTRA_KERNEL_PARAMS"
    '';
    # `toplevel/kernel` is a symlink to the kernel image.
    bootFiles = [
      "${toplevel}/kernel"
      kernelImage
      initrd
    ];
    storeImage = "${nixStoreImage}/store.img";
  };
in
mkLauncher (
  directBoot
  // {
    passthru = {
      modules = baseModules;
      inherit mkLauncher;
      tests.preflight = pkgs.callPackage ./tests/preflight.nix {
        inherit mkLauncher;
        darwinMkLauncher = inputs.self.legacyPackages.aarch64-darwin.qemu-vm.mkLauncher;
      };
      storeImage = nixStoreImage;
      nixosConfig = qemuNixos;
      # Boots a live ISO through this same script and probes the sandbox
      # from both sides. macOS only, and not a Nix check: it needs the
      # hypervisor, sandbox-exec, and the network. `nix run
      # .#qemu-vm-sandbox-check`.
      sandboxCheck = pkgs.callPackage ./sandbox-check { inherit mkLauncher targetSystem; };
    };
  }
)
