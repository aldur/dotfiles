{
  stdenv,
  lib,
  fetchFromGitHub,
  ghostscript,
  gawk,
  makeWrapper,
}:

stdenv.mkDerivation {
  pname = "shrink-pdf";
  version = "1.2-unstable-2026-12-17";

  src = fetchFromGitHub {
    owner = "aklomp";
    repo = "shrinkpdf";
    rev = "12c8189f91e8ff3a038da4dc102877c0dc21f491";
    hash = "sha256-pPtzCqTOpJg3Yt58IPTzDkfNGCg7U1LkevEAvwVfUp0=";
  };

  nativeBuildInputs = [ makeWrapper ];
  buildInputs = [
    ghostscript
    gawk
  ];

  dontBuild = true;

  # Upstream only accepts -h; teach it --help too (used by aldurs-tools' preview).
  postPatch = ''
    helpPatch=$(cat <<'PATCH'
    # Allow --help as a synonym for -h.
    __n=$#
    __i=0
    while [ $__i -lt $__n ]; do
        case "$1" in --help) set -- "$@" -h ;; *) set -- "$@" "$1" ;; esac
        shift
        __i=$((__i + 1))
    done

    while getopts ':hgo:r:t:' flag; do
    PATCH
    )
    substituteInPlace shrinkpdf.sh --replace-fail \
      "while getopts ':hgo:r:t:' flag; do" \
      "$helpPatch"

    # Use the canonical name in usage output instead of the wrapped store path.
    substituteInPlace shrinkpdf.sh --replace-quiet 'usage "$0"' 'usage "shrink-pdf"'
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p $out/bin
    cp shrinkpdf.sh $out/bin/shrink-pdf
    chmod +x $out/bin/shrink-pdf

    runHook postInstall
  '';

  postFixup = ''
    wrapProgram $out/bin/shrink-pdf \
      --prefix PATH : ${
        lib.makeBinPath [
          ghostscript
          gawk
        ]
      }
  '';

  # The newest tag, v1.2, does not have the annotation fix that this package
  # uses.
  passthru.updatePin.args = "--version=branch";
}
