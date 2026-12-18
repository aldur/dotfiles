{
  apple-sdk_26,
  darwinMinVersionHook,
  fetchFromGitHub,
  fetchPypi,
  python3Packages,
  swift,
  swiftpm,
}:

let
  inherit (python3Packages) buildPythonPackage setuptools;
  verify = "nix build .#llm";
  apple-fm-sdk = buildPythonPackage rec {
    pname = "apple-fm-sdk";
    version = "0.2.3";
    pyproject = true;

    src = fetchPypi {
      pname = "apple_fm_sdk";
      inherit version;
      hash = "sha256-xDQTrMHb2d38jZOVjk7R0ozcry3d0yv31dLE86rble4=";
    };

    build-system = [
      setuptools
      python3Packages.wheel
      python3Packages.ctypesgen
    ];
    nativeBuildInputs = [
      swift
      swiftpm
    ];
    buildInputs = [
      apple-sdk_26
      (darwinMinVersionHook "26.0")
    ];

    # The Python backend runs SwiftPM. Nix supplies the SDK and compiler.
    dontUseSwiftpmBuild = true;
    dontUseSwiftpmCheck = true;
    dontUseSwiftpmInstall = true;
    # Use the native SwiftPM backend for both commands. Swift Build requires tapi.
    # ctypesgen defaults to gcc, which the Darwin build environment does not supply.
    postPatch = ''
      sed -i '/# Check macOS version/,/swiftPackageDir =/{ /swiftPackageDir =/!d; }' build_backend.py
      substituteInPlace build_backend.py \
        --replace-fail 'sdk_major = _macos_sdk_major_version()' 'sdk_major = 26' \
        --replace-fail '"swift", "build", "-c"' '"swift", "build", "--build-system=native", "-c"' \
        --replace-fail '"ctypesgen",' '"ctypesgen", "--cpp", "cc -E",'
    '';

    dependencies = [
      python3Packages.build
      setuptools
    ];
    pythonImportsCheck = [ "apple_fm_sdk" ];
    passthru.updatePin = { inherit verify; };
  };
in
buildPythonPackage {
  pname = "llm-apple-foundation";
  version = "0-unstable-2026-11-13";
  pyproject = true;

  src = fetchFromGitHub {
    owner = "simonw";
    repo = "llm-apple-foundation";
    rev = "664986fc5b4911dfdf0a07a213d79a5bae22352d";
    hash = "sha256-tg+srWtDNhD1Yg4zWz+91FqMETeNgU9v29BYu5H2UkA=";
  };

  build-system = [ setuptools ];
  dependencies = [
    apple-fm-sdk
    python3Packages.llm
  ];

  meta.platforms = [ "aarch64-darwin" ];
  passthru = {
    inherit apple-fm-sdk;
    updatePin = {
      args = "--version=branch";
      inherit verify;
    };
  };
}
