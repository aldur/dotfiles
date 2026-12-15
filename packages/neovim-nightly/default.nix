{
  lib,
  stdenv,
  neovim-unwrapped,
  fetchFromGitHub,
  fetchurl,
}:

# Neovim master from source atop stable's dependency set, replacing the
# neovim-nightly-overlay input (which dragged neovim-src and flake-parts into
# the lock and every `nix flake update`). If master outgrows one of stable's
# dependencies this stops building — the CI pin bump notices before a human.
neovim-unwrapped.overrideAttrs (finalAttrs: old: {
  pname = "neovim-nightly";
  version = "stable-unstable-2026-12-11";

  src = fetchFromGitHub {
    owner = "neovim";
    repo = "neovim";
    rev = "d7178fb4939f128d9d62b08e347a1c290277a64f";
    hash = "sha256-asP9/Ce5FrSFMEgSgXT/C/RPZqq5oIrQpdZDvyFyYPE=";
  };

  # The tree inspector needs the info_string field from Markdown 0.5.4.
  treesitter-parsers =
    let
      src = fetchurl {
        url = "https://github.com/tree-sitter-grammars/tree-sitter-markdown/archive/v0.5.4.tar.gz";
        sha256 = "481ce2c1cce7b1130bc8455c186052bd0fa461f1ff488666994c6a3da7fca2ac";
      };
    in
    old.treesitter-parsers
    // {
      markdown = old.treesitter-parsers.markdown.overrideAttrs { inherit src; };
      markdown_inline = old.treesitter-parsers.markdown_inline.overrideAttrs { inherit src; };
    };

  # Stable's patches target its release, not master.
  patches = [ ];

  # nvim reports its own v0.13.0-dev, not this nix-update-friendly label;
  # the functional test suite still runs and must pass.
  dontVersionCheck = true;

  postInstall = (old.postInstall or "") + ''
    # Master changed the name of the desktop entry to
    # org.neovim.nvim.desktop. The neovim wrapper of stable nixpkgs uses
    # the old name. Master installs the entry only on platforms that are
    # not Apple (runtime/CMakeLists.txt, "if(NOT APPLE)"). Make the link
    # only when the entry exists.
    if [ -e $out/share/applications/org.neovim.nvim.desktop ]; then
      ln -s org.neovim.nvim.desktop $out/share/applications/nvim.desktop
    fi
  '';

  # Upstream makes the changelog URL from src.tag. This src has only a rev.
  meta = old.meta // {
    changelog = "https://github.com/neovim/neovim/commits/${finalAttrs.src.rev}";
  };

  passthru = old.passthru or { } // {
    updatePin = {
      # overrideAttrs keeps upstream's meta.position, so nix-update has to be
      # told which file actually holds the pin.
      args = "--version=branch --override-filename packages/neovim-nightly/default.nix";
      verify = "nix build .#lazyvim-nightly";
    };
  };
}
// lib.optionalAttrs stdenv.hostPlatform.isDarwin {
  # On master (neovim/neovim#40625), --listen stops with an error when the
  # socket path is longer than sun_path (104 bytes on macOS). Before, the
  # bind made the path shorter without a message. The test runner sets
  # TMPDIR to a deep path in the build tree (cmake/RunTests.cmake). Here
  # that path is too long, and each test nvim stops immediately. For the
  # socket location, $XDG_RUNTIME_DIR has priority over TMPDIR, and the
  # runner does not change it. The macOS CI of neovim passes only because
  # its checkout path is some bytes shorter.
  preCheck = (old.preCheck or "") + ''
    export XDG_RUNTIME_DIR=$NIX_BUILD_TOP/xdg-run
    mkdir -p "$XDG_RUNTIME_DIR"
  '';
})
