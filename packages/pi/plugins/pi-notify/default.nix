{
  lib,
  runCommandLocal,
  nodejs,
}:

runCommandLocal "pi-notify" { } ''
  ${lib.getExe nodejs} --no-warnings ${../../tests/plugins/pi-notify.mjs} ${./index.ts}
  install -Dm444 ${./index.ts} $out/index.ts
''
