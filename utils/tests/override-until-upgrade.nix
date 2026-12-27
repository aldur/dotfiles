let
  guard = import ../override-until-upgrade.nix;
  boundary =
    before: cutoff: after:
    let
      check =
        upstream: backport:
        let
          package = {
            pname = "test";
            version = upstream;
          };
          replacement = {
            version = if backport then upstream else cutoff;
            marker = "replacement";
          };
          args = if backport then { version = cutoff; } else { };
        in
        builtins.tryEval (guard (args // { inherit package replacement; }));
    in
    builtins.all
      (
        backport:
        (check before backport).value.marker == "replacement"
        && !(check cutoff backport).success
        && !(check after backport).success
      )
      [
        false
        true
      ];
in
assert boundary "0.99.1" "1.0.0" "1.0.1";
assert boundary "0.9.0" "0.10.0" "0.11.0";
assert boundary "0.0.5-unstable-2026-07-26" "0.0.5-unstable-2026-07-27" "0.0.5-unstable-2026-07-28";
true
