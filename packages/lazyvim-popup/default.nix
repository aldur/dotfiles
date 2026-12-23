{
  writeShellApplication,
  lib,
  coreutils,
  tmux-popup-session,
  lazyvim-bin ? "lazyvim",
}:

writeShellApplication {
  name = "lazyvim-popup";

  runtimeInputs = [
    tmux-popup-session
  ];

  runtimeEnv = {
    ENV_BIN = lib.getExe' coreutils "env";
    LAZYVIM_BIN = lazyvim-bin;
  };

  text = builtins.readFile ./lazyvim-popup.sh;
}
