_: prev:
let
  overrideUntilUpgrade = import ../../utils/override-until-upgrade.nix;
in
{
  yubikey-agent = overrideUntilUpgrade {
    package = prev.yubikey-agent;
    note = "Remove the 0.2.0 backport and run the Crostini PIV test.";
    replacement = prev.yubikey-agent.overrideAttrs (final: old: {
      version = "0.2.0";
      src = old.src.override {
        rev = "v${final.version}";
        sha256 = "sha256-YIIw2pqEoG1jZs9uQfhaXM5Tfj6aXTIrpQ4UrAbY/nY=";
      };
      vendorHash = "sha256-yPzy0r5ogxSE6A433OalqcGVuEvtLm+Vn2fRSXfWdk4=";
      doCheck = true;
      subPackages = [ ];
      ldflags = [ "-s" ];
    });
  };
}
