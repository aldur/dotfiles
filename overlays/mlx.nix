# Metal-enabled MLX for Apple Silicon.
#
# nixpkgs builds `mlx` with MLX_BUILD_METAL=OFF (the `metal` shader compiler
# is proprietary and unavailable in the build sandbox), so it does no GPU
# acceleration. Metal support comes from the prebuilt PyPI wheel packaged in
# ../packages/mlx instead.
{
  nixpkgs, # typically nixpkgs-darwin from this flake
  wheelPythonVersion ? null,
  wheelHash ? null,
}:
final: prev:
let
  # Use this flake's Python version even if the caller uses another Nixpkgs revision.
  pythonVersion =
    if wheelPythonVersion != null then
      wheelPythonVersion
    else
      nixpkgs.legacyPackages.${prev.stdenv.hostPlatform.system}.python3.pythonVersion;
in
{
  # The interpreter matching the pinned mlx wheel. Consumers build mlx-lm &
  # co. out of this python's package set instead of hardcoding a version — a
  # wheel/Python bump here carries over on their next flake update.
  mlx-python = final."python${prev.lib.replaceStrings [ "." ] [ "" ] pythonVersion}";

  # Use pythonPackagesExtensions, not `python*Packages.override`: the latter
  # only rebinds the top-level `python*Packages` attr and leaves
  # `python3.pkgs` (what `python3.withPackages` reads) untouched, so the
  # overrides would silently not apply there.
  pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
    (pythonFinal: pythonPrev: {
      mlx = prev.callPackage ../packages/mlx/default.nix {
        inherit (pythonFinal) buildPythonPackage fetchPypi python;
        inherit wheelHash;
        wheelPythonVersion = pythonVersion;
      };
      # mlx-lm >= 0.31 promotes sentencepiece from a test-only to a runtime
      # dependency, but nixpkgs only lists it as a check input — so with
      # checks off it's absent from the runtime closure. Re-add it as a real
      # runtime dep.
      mlx-lm = pythonPrev.mlx-lm.overrideAttrs (oldAttrs: {
        propagatedBuildInputs = (oldAttrs.propagatedBuildInputs or [ ]) ++ [
          pythonFinal.sentencepiece
        ];
      });
    })
  ];
}
