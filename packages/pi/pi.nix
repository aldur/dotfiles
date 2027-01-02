{
  lib,
  stdenv,
  runCommand,
  writeShellApplication,
  writeShellScriptBin,
  coreutils,
  nodejs,
  pnpm,
  pi-coding-agent,
  playwright-lazy ? null,
  modelsCatalog,
  selfUpdates ? true,
  sandboxClient ? false,
  approveProject ? sandboxClient,
  # Plugin derivations to bundle, keyed by name (see ./plugins). Each is
  # auto-loaded on every run through `pi -e <plugin>/index.ts` (a
  # position-independent repeatable flag; a plugin with a different entry
  # point can set `passthru.entryPoint`) — no `pi install` (which git-clones
  # over the network into a mutable ~/.pi and edits pi settings), no flags to
  # remember. Same spirit as llmWithPlugins.
  plugins ? { },
}:

let
  browserEnabled = playwright-lazy != null;
  pluginPaths = map (plugin: plugin.entryPoint or "${plugin}/index.ts") (lib.attrValues plugins);
  cachePaths = builtins.catAttrs "cacheEntryPoint" (lib.attrValues plugins);
  flagsFor = lib.concatMapStringsSep " " (path: "-e ${lib.escapeShellArg path}");
  pluginFlags = flagsFor pluginPaths;
  cacheFlags = flagsFor (pluginPaths ++ cachePaths);

  # Use Pi's loader so the cache keys match the installed plugin paths.
  pluginCache = runCommand "pi-plugin-cache" { } ''
    export HOME="$TMPDIR/home" XDG_CACHE_HOME="$TMPDIR/cache"
    export PI_TELEMETRY=0 PI_SKIP_VERSION_CHECK=1 NODE_COMPILE_CACHE="$TMPDIR/node"
    mkdir -p "$HOME" "$out/node"
    ${lib.getExe pi-coding-agent} --offline --help --no-extensions ${cacheFlags} >/dev/null
    mv "$XDG_CACHE_HOME/pi/jiti" "$out/jiti"
    # Node includes the user ID in the cache directory name.
    for dir in "$NODE_COMPILE_CACHE"/v*-"$UID"; do
      version=''${dir##*/}
      mv "$dir" "$out/node/''${version%-*}"
    done
  '';

  helpSections =
    ''
      llama.cpp provider:
        LLAMA_BASE_URL  Server URL. Set this, or use /login llama.cpp,
                        to enable the provider.

        Example:
          LLAMA_BASE_URL=http://my-server:8080 pi

    ''
    + lib.optionalString (plugins ? pi-openai-discovery) ''
      OpenAI-compatible provider:
        PI_OPENAI_BASE_URL    Server API URL, including /v1.
        PI_OPENAI_API_KEY     API key, if required.
        PI_OPENAI_PROFILE     models.dev provider ID (with --full-model-catalog).
        --full-model-catalog  Load the full models.dev catalog.

    ''
    + lib.optionalString browserEnabled ''
      Browser cache:
        pi browser-prefetch  Install pinned Chromium before an offline session.

    '';

  npmPackage = "@earendil-works/pi-coding-agent";

  # pnpm rather than npm: it does not run dependency lifecycle scripts by
  # default and installs through a content-addressed store, so a compromised
  # release has less to work with. pi detects a pnpm install on its own (the
  # `.pnpm/` in the package path) and self-updates with pnpm from then on.
  #
  # pnpm's own default global directory, so a pnpm run outside this wrapper
  # sees the same install; an exported PNPM_HOME still wins.
  defaultPnpmHome =
    if stdenv.hostPlatform.isDarwin then
      "$HOME/Library/pnpm"
    else
      "\${XDG_DATA_HOME:-$HOME/.local/share}/pnpm";

  # Same spirit as the codex wrapper (modules/home/codex): the Nix build
  # is a bootstrap, and once a self-managed release exists it takes over.
  wrapper = writeShellApplication {
    name = "pi";
    text =
      ''
        browser=${lib.optionalString browserEnabled "${playwright-lazy}/bin/playwright-browser-prefetch"}
        flags=(${lib.optionalString approveProject "--approve "}${pluginFlags})
        export DOTFILES_PI_EXTENSIONS=${lib.escapeShellArg (builtins.toJSON pluginPaths)}
        help_sections=${lib.escapeShellArg "\n${helpSections}"}
      ''
      + builtins.readFile ./launcher.sh
      + lib.optionalString (sandboxClient && pluginPaths != [ ]) ''
        # Each sandbox starts with an empty, private cache.
        cache="''${XDG_CACHE_HOME:-$HOME/.cache}/pi/jiti"
        if [[ ! -e "$cache" && ''${#flags[@]} -gt 0 ]]; then
          ${coreutils}/bin/mkdir -p "$cache"
          ${coreutils}/bin/cp ${pluginCache}/jiti/* "$cache/"
        fi
        if [[ -z ''${NODE_COMPILE_CACHE:-} && -z ''${NODE_DISABLE_COMPILE_CACHE:-} ]]; then
          for dir in ${pluginCache}/node/*; do
            cache="''${TMPDIR:-/tmp}/node-compile-cache/''${dir##*/}-$UID"
            if [[ ! -e "$cache" ]]; then
              ${coreutils}/bin/mkdir -p "$cache"
              ${coreutils}/bin/cp "$dir"/* "$cache/"
            fi
          done
        fi
      ''
      + lib.optionalString selfUpdates (
        ''
          pnpm_home="''${PNPM_HOME:-${defaultPnpmHome}}"
          pnpm_tools=${lib.makeBinPath [ nodejs pnpm ]}
          npm_package=${npmPackage}
        ''
        + builtins.readFile ./self-update.sh
      )
      + ''
        run_pi ${if sandboxClient then "pi" else lib.getExe pi-coding-agent} "$@"
      '';
  };
  configSync = import ./config-sync {
    inherit
      lib
      runCommand
      writeShellScriptBin
      nodejs
      pi-coding-agent
      ;
  };
in

# Wrapped in a derivation of its own only to keep the versioned name (a
# writeShellApplication is named after its binary).
runCommand "pi-with-plugins-${pi-coding-agent.version}"
  {
    # Plugins stay reachable so an override can extend `pi.plugins`.
    passthru = {
      inherit plugins configSync modelsCatalog browserEnabled;
      skills = import ../../skills;
    };
    meta = pi-coding-agent.meta // {
      mainProgram = "pi";
      description = "pi-coding-agent bundled with plugins";
    };
  }
  ''
    mkdir -p $out/bin $out/share/fish/vendor_completions.d
    cp ${./completions/pi.fish} $out/share/fish/vendor_completions.d/pi.fish
    ln -s ${lib.getExe wrapper} $out/bin/pi
  ''
