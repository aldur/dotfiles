{
  runCommandLocal,
}:

# Use the packages/agent-statusline layout for the pi footer.
runCommandLocal "pi-statusline" { } ''
  install -Dm444 ${./index.ts} $out/index.ts
''
