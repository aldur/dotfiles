# Run the selected steps in Home Manager order.
{ pkgs, inputs }:
home: steps:
let
  entries = (inputs.home-manager.lib.hm.dag.topoSort home.config.home.activation).result;
  selected = builtins.filter (entry: builtins.elem entry.name steps) entries;
in
assert builtins.length selected == builtins.length steps;
pkgs.writeShellScript "test-home-activation" ''
  set -e
  ${home.config.lib.bash.initHomeManagerLib}
  ${pkgs.lib.concatMapStringsSep "\n" (entry: entry.data) selected}
''
