let
  fish = ".local/state/fish";
  fishData = ".local/share/fish";
in
{
  inherit fish fishData;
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

  lazyvim = [ ".local/state/lazyvim" ];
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
