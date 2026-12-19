{
  vimUtils,
  fetchFromGitHub,
}:

vimUtils.buildVimPlugin {
  pname = "tinymd.nvim";
  version = "0-unstable-2026-12-19";

  src = fetchFromGitHub {
    owner = "aldur";
    repo = "tinymd.nvim";
    rev = "1616047835bb75985b3278d34f616a04cad134b7";
    hash = "sha256-hGsapLB0Sy+uLSvD+1UPmQuXnVYkpApyAclzT+w7aGE=";
  };

  # Tracks its default branch; nothing is tagged upstream.
  passthru.updatePin.args = "--version=branch";
}
