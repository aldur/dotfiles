let
  fish = ".local/state/fish";
  fishData = ".local/share/fish";
  lazyvim = [ ".local/state/lazyvim" ];
in
{
  inherit fish fishData lazyvim;
  # Paths also occur as fields in tmpfiles rules.
  statePattern = "[a-zA-Z0-9._+@-]+(/[a-zA-Z0-9._+@-]+)*";
  # Protect these directories, their parents and their contents.
  protected = [
    ".ssh"
    ".config/autostart"
    ".config/direnv"
    ".config/fish"
    ".config/systemd"
    ".cache/fish"
    ".local/bin"
    ".local/share/direnv"
    fishData
    ".local/share/systemd"
  ];

  # A writable ephemeral home can retain more state than a read-only home.
  base = [
    "Documents/"
    "Work/"
    ".cache/nix"
    ".local/state/nix"
    ".local/state/lazygit"
    {
      directory = ".local/state/gh-token";
      mode = "0700";
    }
    ".local/share/atuin"
    ".local/share/direnv"
    fishData
    {
      directory = ".ssh";
      mode = "0700";
    }
  ];

  # Home Manager supplies the configuration. Keep the application data separate.
  managed =
    lib: programs:
    let
      hasLazyvim = programs.aldur.lazyvim.enable or false;
    in
    {
      state = [
        ".local/state/nvim"
        ".local/state/nix"
      ]
      ++ lib.optionals hasLazyvim lazyvim
      ++ lib.optional (programs.gpg.enable or false) ".gnupg/private-keys-v1.d"
      ++ lib.optional (programs.lazygit.enable or false) ".local/state/lazygit"
      ++ lib.optional (programs.aldur.secrets.enable or false) ".local/state/gh-token"
      ++ lib.optional (programs.atuin.enable or false) ".local/share/atuin"
      ++ lib.optional (programs.zoxide.enable or false) ".local/share/zoxide"
      ++ lib.optionals (programs.aldur.antigravity.enable or false) [
        ".gemini/antigravity-cli/.sandbox-auth"
        ".gemini/antigravity-cli/conversations"
        ".gemini/antigravity-cli/brain"
      ]
      ++ lib.optionals (programs.aldur.claude-code.enable or false) [
        ".claude/.sandbox-auth"
        ".claude/projects"
        ".claude/sessions"
      ]
      ++ lib.optionals (programs.pi.enable or false) [
        ".pi/agent/.sandbox-auth"
        ".pi/agent/.sandbox-models"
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
      ++ lib.optionals hasLazyvim [
        ".cache/lazyvim"
        ".cache/wiki.vim"
      ];
    };

  llm = [ ".config/io.datasette.llm" ];

  claudeDirectories = [
    ".claude"
    ".local/share/claude/versions"
  ];

  claudeFiles = [ ".claude.json" ];

  codexDirectories = [
    {
      directory = ".codex";
      mode = "0700";
    }
  ];
}
