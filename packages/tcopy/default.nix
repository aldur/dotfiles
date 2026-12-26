{
  writeArgcApplication,
  coreutils,
  tmux,
}:

writeArgcApplication {
  name = "tcopy";
  file = ./tcopy.sh;
  runtimeInputs = [ coreutils tmux ];
}
