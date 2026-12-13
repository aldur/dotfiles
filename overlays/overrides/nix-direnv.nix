_final: prev: {
  nix-direnv = import ../../utils/override-until-upgrade.nix {
    package = prev.nix-direnv;
    version = "3.2.1";
    note = "Drop the patch when nix-direnv uses log_status for the list of newer files.";
    replacement = prev.nix-direnv.override {
      # resholve copies the source before the patch phase.
      fetchFromGitHub =
        args:
        prev.applyPatches {
          src = prev.fetchFromGitHub args;
          patches = [ ./nix-direnv-log-status-file-list.patch ];
        };
    };
  };
}
