{ self }:
final: prev:
let
  # `legacyPackages` reuses the flake's memoized, un-overlaid package set.
  unstable = self.inputs.nixpkgs-unstable.legacyPackages.${prev.stdenv.hostPlatform.system};
in
{
  nomicfoundation-solidity-language-server =
    prev.callPackage
      ../packages/nomicfoundation-solidity-language-server/nomicfoundation-solidity-language-server.nix
      { };

  solidity-docset = prev.callPackage ../packages/solidity-docset { };

  gpg-encrypt = prev.callPackage ../packages/gpg-encrypt/gpg-encrypt.nix { };
  totp-cli = final.callPackage ../packages/totp-cli-ephemeral { inherit (prev) totp-cli; };

  # Headless: they only shell out to `gs`, and the default ghostscript build
  # carries X11 and gtk (~95M) for a window no wrapper ever opens.
  shrink-pdf = prev.callPackage ../packages/shrink-pdf { ghostscript = prev.ghostscript_headless; };
  flatten-pdf = prev.callPackage ../packages/flatten-pdf { ghostscript = prev.ghostscript_headless; };
  watermark-pdf = prev.callPackage ../packages/watermark-pdf { };
  split-pdf = prev.callPackage ../packages/split-pdf { };
  totp-qr-decode = prev.callPackage ../packages/totp-qr-decode { };
  qr-encode = prev.callPackage ../packages/qr-encode { };
  flake-lock-cooldown = prev.callPackage ../packages/flake-lock-cooldown { };
  git-verify-ssh = final.callPackage ../packages/git-verify-ssh {
    git = final.gitMinimal-runtime;
  };
  update-pins = prev.callPackage ../packages/update-pins { };
  neovim-nightly = prev.callPackage ../packages/neovim-nightly { };

  aldurs-dotfiles-version = prev.callPackage ../packages/aldurs-dotfiles-version { inherit self; };
  faraday = prev.callPackage ../packages/faraday { };
  usrbin = prev.callPackage ../packages/usrbin { };
  fps = prev.callPackage ../packages/fps { };
  lstrip = prev.callPackage ../packages/lstrip { };
  nospace = prev.callPackage ../packages/nospace { };
  trim = prev.callPackage ../packages/trim { };
  claude-skills = prev.callPackage ../packages/claude-skills { };
  remarks = prev.callPackage ../packages/remarks { };
  tmux-palette = prev.callPackage ../packages/tmux-palette { };
  tcopy = prev.callPackage ../packages/tcopy { };
  lazyvim-popup = prev.callPackage ../packages/lazyvim-popup { };
  tmux-popup-session = prev.callPackage ../packages/tmux-popup-session { };
  lazygit-popup = final.callPackage ../packages/lazygit-popup { };
  taskmd-ui = final.callPackage ../packages/taskmd-ui { };
  taskmd-ui-popup = final.callPackage ../packages/taskmd-ui-popup { };

  llmcat = prev.callPackage ../packages/llmcat/llmcat.nix { };

  agent-log = final.callPackage ../packages/agent-log { };
  tavily-cli = final.callPackage ../packages/tavily-cli { };

  llm-mlx = prev.callPackage ../packages/llm-mlx { };
  llm-apple-foundation = prev.callPackage ../packages/llm-apple-foundation.nix { };
  llmWithPlugins = (prev.python3.withPackages (
    ps:
    [
      ps.llm
      ps.llm-ollama
      ps.llm-gguf
      ps.llm-openrouter
      ps.llm-docs
      # https://github.com/simonw/llm-llama-server/issues/7
      (ps.llm-llama-server.overridePythonAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          substituteInPlace llm_llama_server.py \
            --replace-fail '    key = "sk-llama-server"' "" \
            --replace-fail 'class LlamaServer(Chat):' 'class _ResolvedKey(str):
              pass


          class _ServerAuth:
              needs_key = "llama-server"
              key_env_var = "LLAMA_API_KEY"

              def get_key(self, explicit_key=None):
                  # Chat.get_client calls get_key again. Resolve aliases only once.
                  if isinstance(explicit_key, _ResolvedKey):
                      return explicit_key
                  key = llm.get_key(explicit_key, env_var=self.key_env_var)
                  return _ResolvedKey(key or "sk-llama-server")


          class LlamaServer(_ServerAuth, Chat):' \
            --replace-fail 'AsyncLlamaServer(AsyncChat)' 'AsyncLlamaServer(_ServerAuth, AsyncChat)'
        '';
      }))
    ]
    ++ prev.lib.optionals (
      prev.stdenv.hostPlatform.isDarwin && prev.stdenv.hostPlatform.isAarch64
    ) [
      final.llm-mlx
      final.llm-apple-foundation
    ]
  )).override {
    makeWrapperArgs = [ "--set HF_HUB_DISABLE_TELEMETRY 1" ];
  };

  markdownlint-cli2 = final.callPackage ../packages/markdownlint-cli2 {
    markdownlint-cli2-unwrapped = prev.markdownlint-cli2;
  };

  uvc-util = prev.callPackage ../packages/uvc-util { };
  c920-defaults = final.callPackage ../packages/c920-defaults { };
}
// import ../packages/pi/overlay.nix { inherit final prev unstable; }
