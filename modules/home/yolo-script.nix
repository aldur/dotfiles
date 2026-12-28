# Build an `<agent>-yolo` script: the agent without permission prompts, in
# the agent sandbox when it is enabled. Wrapper flags come first; everything
# after them goes to the agent. `--no-sandbox` runs the agent on the host
# for one launch, with a warning.
#
# Set session for clients with a login check. It receives the startup mode
# and the client arguments. Other clients use the launch and sandbox arrays in text.
# Each wrapper flag is available as `argc_<flag>`.
{
  pkgs,
  sandboxPackage,
  agent,
  client ? null,
  describe,
  sandbox,
  launchPrefix ? null,
  flags ? { },
  runtimeInputs ? [ ],
  session ? null,
  text,
}:
let
  inherit (pkgs) lib;
  sandboxed = sandbox && pkgs.stdenv.hostPlatform.isLinux;
  pin = (lib.importJSON ../../flake.lock).nodes.nixpkgs-unstable.locked;
  # Evaluate release metadata only on an explicit update.
  updater = pkgs.writeText "update-${agent}.nix" ''
    let
      source = builtins.getFlake "github:NixOS/nixpkgs/${pin.rev}?narHash=${pin.narHash}";
      pkgs = import source {
        overlays = [];
        config.allowUnfreePredicate = p: p.pname == "claude-code";
      };
      read = url: builtins.readFile (builtins.fetchurl url);
      json = url: builtins.fromJSON (read url);
      version = value:
        assert builtins.match "[0-9]+[.][0-9]+[.][0-9]+" value != null;
        value;
      github = repo: prefix: file:
        let
          release = json "https://api.github.com/repos/''${repo}/releases/latest";
          asset = pkgs.lib.findSingle (a: a.name == file) null null release.assets;
          tag = release.tag_name;
        in {
          version = version (pkgs.lib.removePrefix prefix tag);
          src = pkgs.fetchurl {
            url = "https://github.com/''${repo}/releases/download/''${tag}/''${file}";
            sha256 = pkgs.lib.removePrefix "sha256:" asset.digest;
          };
        };
      binary = pname: release: attrs: pkgs.stdenvNoCC.mkDerivation ({
        inherit pname;
        inherit (release) version src;
        dontUnpack = true;
        dontStrip = true;
        doInstallCheck = true;
        nativeInstallCheckInputs = [ pkgs.writableTmpDirAsHomeHook pkgs.versionCheckHook ];
        versionCheckKeepEnvironment = [ "HOME" ];
        versionCheckProgramArg = "--version";
        meta.mainProgram = "${agent}";
      } // attrs);
      base = "https://downloads.claude.ai/claude-code-releases";
      latest = version (pkgs.lib.trim (read (base + "/latest")));
      manifest = json (base + "/" + latest + "/manifest.zst.json");
    in {
      claude = assert manifest.version == latest; pkgs.claude-code.override { inherit manifest; };
      codex = binary "codex"
        (github "openai/codex" "rust-v" "codex-package-${pkgs.stdenv.hostPlatform.parsed.cpu.name}-unknown-linux-musl.tar.zst") {
          nativeBuildInputs = [ pkgs.zstd ];
          installPhase = "mkdir -p $out && tar -xf $src -C $out";
        };
      pi = let
        release = github "earendil-works/pi" "v" "pi-coding-agent-install-package-lock.json";
        lock = pkgs.lib.importJSON release.src;
        package = lock.packages."";
        authPatch = ${builtins.toJSON (client.sandboxAuthPatch or "")};
        # Pi omits integrity hashes for its own packages from the release lock.
        withIntegrity = path: dep:
          if path == "" || dep ? integrity then dep else
          let
            name = pkgs.lib.removePrefix "node_modules/" path;
            dist = (json "https://registry.npmjs.org/''${name}/''${dep.version}").dist;
          in assert dist.tarball == dep.resolved;
          dep // { inherit (dist) integrity; };
      in assert package.version == release.version;
      pkgs.importNpmLock.buildNodeModules {
        inherit package;
        inherit (pkgs) nodejs;
        packageLock = lock // { packages = builtins.mapAttrs withIntegrity lock.packages; };
        derivationArgs = {
          pname = "pi-coding-agent";
          nativeBuildInputs = [ pkgs.makeWrapper ];
          npmRebuildFlags = [ "--ignore-scripts" ];
          postInstall = "
            dist=$out/node_modules/@earendil-works/pi-coding-agent/dist
            substituteInPlace $dist/core/auth-storage.js ''${authPatch}
            makeWrapper ''${pkgs.nodejs}/bin/node $out/bin/pi --add-flags $dist/cli.js
            test $($out/bin/pi --version) = $version
          ";
        };
      };
    }.${agent}
  '';
  prefixFlags = if launchPrefix == null then { } else launchPrefix.flags;
  allFlags = flags // {
    no-sandbox = "Run on the host, outside the agent sandbox";
  };
  cli = (import ./agent-sandbox/options.nix { inherit lib pkgs; }).cli agent;
  optionNames = map (name: lib.removeSuffix "*" name) (lib.attrNames cli.options);
  names = lib.attrNames allFlags;
  baseFlags = names ++ lib.attrNames cli.flags;
  reserved =
    baseFlags
    ++ optionNames
    ++ [
      "help"
      "version"
    ];
  variables = map (name: "argc_" + lib.replaceStrings [ "-" ] [ "_" ] name) names;
in
assert lib.all (
  name: builtins.match "[a-z][a-z0-9-]*" name != null && !(builtins.elem name reserved)
) (lib.attrNames prefixFlags);
pkgs.writeArgcApplication {
  name = "${agent}-yolo";
  runtimeInputs = runtimeInputs ++ lib.optional (sandboxed && session != null) pkgs.util-linux;
  passthru = {
    inherit client;
    wrapperFlags = baseFlags ++ lib.attrNames prefixFlags;
    wrapperOptions = optionNames;
  };
  text = ''
    # @describe ${describe}
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: description: "# @flag --${name} ${description}") (allFlags // prefixFlags)
    )}
    ${cli.annotations}
    # @arg args~ Arguments for ${agent}
    declare ${lib.concatStringsSep " " variables}
    # Keep client arguments out of argc. It interprets "help" even after "--".
    launch=(${lib.optionalString (launchPrefix != null) (lib.escapeShellArgs launchPrefix.command)})
    wrapper_args=()
    sandbox_args=()
    while [ $# -gt 0 ]; do
      case "$1" in
        ${lib.optionalString (prefixFlags != { }) ''
          ${lib.concatMapStringsSep " | " (name: "--${name}") (lib.attrNames prefixFlags)})
            launch+=("$1")
            wrapper_args+=("$1")
            ;;
        ''}
        ${lib.concatMapStringsSep " | " (name: "--${name}") (lib.attrNames cli.flags)})
          sandbox_args+=("$1")
          wrapper_args+=("$1")
          ;;
        ${lib.concatMapStringsSep " | " (name: "--${name}") optionNames})
          if [ $# -lt 2 ]; then
            echo "${agent}-yolo: $1 requires a value" >&2
            exit 1
          fi
          sandbox_args+=("$1" "$2")
          wrapper_args+=("$1" "$2")
          shift
          ;;
        ${lib.concatMapStringsSep " | " (name: "--${name}=*") optionNames})
          sandbox_args+=("$1")
          wrapper_args+=("$1")
          ;;
        ${
          lib.concatMapStringsSep " | " (name: "--${name}") names
        } | -h | --help) wrapper_args+=("$1") ;;
        --) shift; break ;;
        *) break ;;
      esac
      shift
    done
    eval "$(argc --argc-eval "$0" "''${wrapper_args[@]}" --)"

    sandbox=()
    if [ "''${#sandbox_args[@]}" -gt 0 ] && ${
      if sandboxed then ''[ "''${argc_no_sandbox:-0}" -eq 1 ]'' else "true"
    }; then
      echo "${agent}-yolo: sandbox options require the agent sandbox to be enabled" >&2
      exit 1
    fi
    if [ "''${argc_no_sandbox:-0}" -eq 1 ]; then
      echo "${agent}-yolo: ${
        if sandboxed then
          "WARNING: running on the host, outside the sandbox"
        else
          "there is no agent sandbox on this host"
      }" >&2
    ${lib.optionalString sandboxed ''
      else
        ${
          if client == null then
            ''
              if [ "''${1-}" = update ]; then
                echo "${agent}-yolo: update the pinned client through Nix" >&2
                exit 1
              fi
            ''
          else
            ''
              state="$HOME/.local/state/nix/agent-clients"
              link="$state/${agent}"
              if [ "''${1-}" = update ]; then
                if [ "$#" -ne 1 ]; then
                  echo "usage: ${agent}-yolo update" >&2
                  exit 1
                fi
                cd "$HOME"
                ${pkgs.coreutils}/bin/install -d -m 700 "$state"
                exec ${pkgs.nix}/bin/nix build --refresh --impure --print-out-paths --out-link "$link" --file ${updater}
              fi
              client_bin=
              select_client() {
                local name=$1 package=$2 version=$3 fallback=$4 candidate
                candidate=$(${pkgs.coreutils}/bin/readlink "$state/$name" || true)
                if [[ "$candidate" =~ ^/nix/store/[a-z0-9]{32}-"$package"-([0-9]+[.][0-9]+[.][0-9]+)$ ]] &&
                   [[ -x "$candidate/bin/$name" ]] &&
                   printf '%s\n' "$version" "''${BASH_REMATCH[1]}" | ${pkgs.coreutils}/bin/sort -VCu; then
                  client_bin="$candidate/bin:$client_bin"
                elif [ -n "$fallback" ]; then
                  client_bin="$fallback:$client_bin"
                fi
              }
              for profile in "''${argc_profile[@]}"; do
                case "$profile" in
                  ${lib.concatStringsSep "\n" (
                    lib.mapAttrsToList (name: other: ''
                      ${name}) select_client ${name} ${lib.getName other} ${lib.getVersion other} "" ;;
                    '') (builtins.removeAttrs (sandboxPackage.clients or { }) [ agent ])
                  )}
                esac
              done
              select_client ${agent} ${lib.getName client} ${lib.getVersion client} ${lib.getBin client}/bin
            ''
        }
        sandbox=(${lib.getExe sandboxPackage} "''${sandbox_args[@]}")
        if [ -z "''${argc_profile+x}" ]; then
          sandbox+=(--profile ${agent})
        fi
        sandbox+=(--)
        ${lib.optionalString (client != null) ''
          sandbox+=(${pkgs.coreutils}/bin/env "PATH=$client_bin$PATH")
        ''}
    ''}fi
    ${lib.optionalString (client != null) ''export PATH="$PATH:${lib.getBin client}/bin"''}
    ${text}
    ${lib.optionalString (session != null) ''
      session=(${session})
      mode=host
      if [ "''${#sandbox[@]}" -gt 0 ]; then
        mode=sandbox
        if [ -t 0 ] && ! ${pkgs.python3}/bin/python3 -I ${./agent-sandbox/launch.py} --login-current ${agent}; then
          # Let the login check finish before handling terminal closure or Ctrl-C.
          trap 'exit 129' HUP
          trap 'exit 0' INT
          setsid --wait "''${launch[@]}" "''${sandbox[@]}" "''${session[@]}" check "$@" </dev/null
          trap - HUP INT
          mode=checked
        fi
      fi
      exec "''${launch[@]}" "''${sandbox[@]}" "''${session[@]}" "$mode" "$@"
    ''}
  '';
}
