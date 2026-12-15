{
  lib,
  runCommand,
  stdenv,
  # Pins found by utils/discover-pins.nix for this system.
  discovered,
}:

# Asserts that every package fetching a pinned source carries a
# `passthru.updatePin`, and that what it carries is well-formed.
#
# The pin and the instructions for bumping it live in the same file, so there
# is no list to fall out of step with the code; this only enforces that the
# marker is there. A pinned package added without one fails the flake check
# rather than silently never being bumped.
#
# Pure evaluation, so the cheap `nix flake check --no-build` job catches it.

let
  problems = import ../utils/validate-pins.nix { inherit lib; allowCooldown = true; } discovered;
in

# Concatenated rather than written as an indented string: interpolating newlines
# into one of those does not re-indent, and the report comes out ragged.
lib.throwIf (problems != [ ]) (
  "pinned packages (${stdenv.hostPlatform.system}):\n  "
  + lib.concatStringsSep "\n  " problems
  + "\n\n  Add `passthru.updatePin = { };` next to the pin, or"
  + " `passthru.updatePin.exempt = \"<reason>\";` if it cannot be bumped."
) (runCommand "pinned-packages-check" { } "touch $out")
