{ final, prev, unstable }:
let
  # Both the source build and the updater put Pi's lock next to the shared login.
  sandboxAuthPatch = ''--replace-fail 'join(getAgentDir(), "auth.json")' 'process.env.PI_SANDBOX_AUTH_FILE ?? join(getAgentDir(), "auth.json")' '';
  piModelsCatalog = final.callPackage ./models-catalog { };
in
{
  # pi releases often; stable nixpkgs lags too far behind, so follow
  # unstable by default. Build it with the stable Node toolchain: slim.nix
  # re-points the stable node paths at the one runtime node of this repo,
  # and an unstable node would stay behind as a twin. Both channels ship
  # Node 24, which strips TS types by default.
  pi-coding-agent = import ../../utils/override-until-upgrade.nix {
    package = unstable.pi-coding-agent;
    version = "1.11.1";
    note = "Review packages/pi/pi-availability-race.patch. Check if model selection waits for the latest refresh.";
    replacement =
      (unstable.pi-coding-agent.override { inherit (prev) buildNpmPackage; }).overrideAttrs
        (old: {
          patches = (old.patches or [ ]) ++ [ ./pi-availability-race.patch ];
          passthru = (old.passthru or { }) // { inherit sandboxAuthPatch; };
          postPatch = (old.postPatch or "") + ''
            substituteInPlace packages/coding-agent/src/core/auth-storage.ts ${sandboxAuthPatch}
          '';
        });
  };

  piPlugins = {
    # final.callPackage: the build-time checks must see the same
    # pi-coding-agent (above) that the wrapper runs.
    pi-keep-model = final.callPackage ./plugins/pi-keep-model { };
    pi-llama-effort = final.callPackage ./plugins/pi-llama-effort { };
    pi-no-docs = final.callPackage ./plugins/pi-no-docs { };
    pi-notify = prev.callPackage ./plugins/pi-notify { };
    pi-startup-header = prev.callPackage ./plugins/pi-startup-header { };
    pi-openai-discovery = final.callPackage ./plugins/pi-openai-discovery {
      modelsCatalog = piModelsCatalog;
    };
    pi-project-models = prev.writeTextDir "index.ts" (builtins.readFile ./plugins/pi-project-models/index.ts);
    pi-statusline = prev.callPackage ./plugins/pi-statusline { };
    pi-prompt-stash = final.callPackage ./plugins/pi-prompt-stash { };
    pi-daybreak = final.callPackage ./plugins/pi-daybreak { };
    pi-subagent = final.callPackage ./plugins/pi-subagent { };
    pi-system-prompt = final.callPackage ./plugins/pi-system-prompt { };
    pi-throughput = final.callPackage ./plugins/pi-throughput { };
    pi-web-access = prev.buildNpmPackage (finalAttrs: {
      pname = "pi-web-access";
      version = "0.49.0";
      src = prev.fetchFromGitHub {
        owner = "nicobailon";
        repo = "pi-web-access";
        tag = "v${finalAttrs.version}";
        hash = "sha256-9ObBLnQFzfvq/3s27RGeW+VXwaK5x5Sz9wI8ihLWpRw=";
      };
      postPatch = ''
        # Keep keyless providers when Exa fails or returns no results.
        substituteInPlace gemini-search.ts \
          --replace-fail '"bocha", "ollama", "perplexity"] as const' \
                         '"bocha", "ollama", "perplexity", "keenable", "duckduckgo"] as const'
      '';
      npmDepsHash = "sha256-mM4IjU8aeIQOyGwvG0T5rhvCFo+XhjQ4tfScnAYZLg4=";
      npmFlags = [
        "--ignore-scripts"
        "--omit=dev"
        "--omit=peer"
      ];
      nativeBuildInputs = [ prev.esbuild ];
      buildPhase = ''
        esbuild index.ts --bundle --platform=node --format=esm --packages=external --outfile=dist/index.js
      '';
      installPhase = ''
        mkdir -p "$out"
        # The CLI scripts would add a second Node runtime to the image.
        rm -r node_modules/.bin node_modules/defuddle/dist/cli.js node_modules/which/bin
        cp -r node_modules package.json "$out/"
        install -Dm644 dist/index.js "$out/dist/index.js"
      '';
      passthru.updatePin.verify = "nix build .#pi .#checks.x86_64-linux.pi-standalone";
      passthru.entryPoint = "${finalAttrs.finalPackage}/dist/index.js";
    });
  };
  pi = prev.callPackage ./pi.nix {
    inherit (final) playwright-lazy;
    plugins = final.piPlugins;
    modelsCatalog = piModelsCatalog;
  };
}
