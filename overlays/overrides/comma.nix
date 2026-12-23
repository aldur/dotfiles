_final: prev: {
  comma = import ../../utils/override-until-upgrade.nix {
    package = prev.comma;
    version = "2.4.3";
    note = "Check if comma stops at the nearest shell before hidepid blocks an older ancestor.";
    replacement = prev.comma.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ./comma-nearest-shell.patch ];
    });
  };
}
