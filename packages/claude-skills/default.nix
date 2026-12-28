{
  stdenvNoCC,
  fetchFromGitHub,
}:

# Anthropic's first-party skills, pointed at by modules/home/claude.
stdenvNoCC.mkDerivation {
  pname = "claude-skills";
  version = "0-unstable-2026-12-22";

  src = fetchFromGitHub {
    owner = "anthropics";
    repo = "skills";
    rev = "719bc4d770751e89b8937629f83a2f87bcdef070";
    hash = "sha256-xpSuQcB2C81rJ4PZmTVooP7ZImtxVAbYtRzOsiNC2/I=";
  };

  installPhase = ''
    runHook preInstall
    cp -r . $out
    runHook postInstall
  '';

  # Ship the skills exactly as upstream wrote them: fixup would rewrite the
  # `#!/bin/bash` shebangs in skills/web-artifacts-builder/scripts to point at
  # a store bash, which is not what Claude Code reads them as.
  dontFixup = true;

  # Tracks its default branch; nothing is tagged upstream.
  passthru.updatePin.args = "--version=branch";
}
