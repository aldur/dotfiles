{ pkgs }: {
  description = "Create or switch to a git worktree for a (new) branch";
  body = ''
    set -l sha256sum ${pkgs.coreutils}/bin/sha256sum
  '' + builtins.readFile ./gw.fish;
}
