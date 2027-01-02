{
  writeShellApplication,
  jq,
  git,
}:

writeShellApplication {
  name = "agent-statusline";
  runtimeInputs = [
    jq
    git
  ];
  text = builtins.readFile ./agent-statusline.sh;
}
