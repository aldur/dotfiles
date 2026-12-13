{
  lib,
  stdenv,
  runCommand,
  closureInfo,
  git,
  # The two editor builds, bound by ./default.nix.
  lazyvim,
  lazyvim-light,
}:

# The editor is split into nixCats categories (packages/lazyvim): `general`
# is a survival kit and the language tooling rides per-language categories.
# This pins the split down from both sides — the full build must keep every
# heavy tool, the light build must never regain one — and starts each
# headless, which catches lua errors and any plugin lazy.nvim would try (and,
# sandboxed, fail) to fetch from the network. The full build must also
# *attach* one server per stripped runtime path, not merely ship it.
#
# Store paths being present is the weaker half. The editor has broken with
# every path in place — grammars shipped without their queries, a server whose
# `root_dir` threw before it could attach — so ./lazyvim-probe.lua asserts the
# rest from inside a running editor, once per variant.

let
  fullClosure = closureInfo { rootPaths = [ lazyvim ]; };
  lightClosure = closureInfo { rootPaths = [ lazyvim-light ]; };

  # No grammar list is restated here. Which languages ship is the build's to
  # say (packages/lazyvim/grammars.nix), and a copy of it would only drift into
  # asserting a set nothing ships. What this check owns is the *shape*: each
  # variant clears a floor, the light set is contained in the full one, and
  # the languages below prove themselves by actually highlighting. The size
  # of the curated parser set is checks/slim-closures.nix's budget to keep.
  #
  # Written to `sample.<ext>` and opened: filetype detection runs off the
  # extension and the treesitter language off the filetype (sh → bash,
  # rs → rust), so this walks the same resolution an opened file does — which
  # is why the extension, not the language, names the file. Snippets are short
  # enough to stay obvious and long enough to carry a highlight; a grammar
  # missing its queries yields captures for none of them.
  samples = lang: ext: text: { inherit lang ext text; };

  curatedSamples = [
    (samples "bash" "sh" ''echo "hi"'')
    (samples "json" "json" ''{ "a": 1 }'')
    (samples "lua" "lua" "local x = 1")
    (samples "markdown" "md" "# hi")
    (samples "nix" "nix" "{ foo = 1; }")
    (samples "python" "py" "import os")
    (samples "toml" "toml" "a = 1")
    (samples "vim" "vim" "set number")
    (samples "xml" "xml" "<a>b</a>")
    (samples "yaml" "yaml" "a: 1")
  ];

  extraSamples = [
    (samples "beancount" "beancount" "2024-01-02 * \"Store\" \"Thing\"\n  Assets:Cash  -10.00 USD")
    (samples "go" "go" "package main\n\nfunc main() {}")
    (samples "rust" "rs" "fn main() {}")
    (samples "typescript" "ts" "const a: number = 1;")
  ];

  # Formatter, input and the exact output the shipped binary produces. LazyVim
  # configures a superset of what the editor ships and conform skips the rest
  # in silence, so only the result tells the two apart. `nixfmt` rides the
  # `nix` category; `stylua` and `shfmt` are in `general`, so they must work
  # in both variants. Markdown without its tooling must preserve the text.
  generalFormats = [
    {
      ext = "lua";
      input = "local  x   =  1\n";
      want = "local x = 1";
    }
    {
      ext = "sh";
      input = "if true; then\necho hi\nfi\n";
      want = "if true; then\n  echo hi\nfi";
    }
    {
      ext = "md";
      input = "# Stop!\n\n## Details:\n\n### Really?\n\n#### Done.\n\nHard break  \nNext line\n";
      want = "# Stop!\n\n## Details:\n\n### Really?\n\n#### Done.\n\nHard break  \nNext line";
    }
    {
      ext = "mdx";
      input = "# Stop!\n\n## Details:\n\n### Really?\n\n#### Done.\n\nHard break  \nNext line\n";
      want = "# Stop!\n\n## Details:\n\n### Really?\n\n#### Done.\n\nHard break  \nNext line";
    }
  ];
  nixFormat = {
    ext = "nix";
    input = "{foo=1;}\n";
    want = "{ foo = 1; }";
  };
  # The full editor keeps markdownlint fixes (MD022 adds heading spacing),
  # while MD026 must leave heading punctuation alone in Markdown and MDX.
  markdownFormats =
    map
      (ext: {
        inherit ext;
        input = "# Stop!\n## Details:\n### Really?\n#### Done.\n";
        want = "# Stop!\n\n## Details:\n\n### Really?\n\n#### Done.";
      })
      [
        "md"
        "mdx"
      ];

  # A word each dictionary knows and one no dictionary does, so a spellfile
  # that is on the runtimepath but never read is still a failure.
  spells = [
    {
      lang = "it";
      known = "gatto";
      unknown = "qwertyuiop";
    }
    {
      lang = "es";
      known = "gato";
      unknown = "qwertyuiop";
    }
  ];

  # Separate builds let Nix run the tests in parallel. Each editor gets its own state.
  runEditor =
    name: script:
    runCommand "lazyvim-${name}" { nativeBuildInputs = [ git ]; } (
      ''
        export HOME=$TMPDIR \
          XDG_CONFIG_HOME=$TMPDIR/.config \
          XDG_DATA_HOME=$TMPDIR/.data \
          XDG_STATE_HOME=$TMPDIR/.state
      ''
      + script
    );

  full = lib.getExe' lazyvim "lazyvim";
  light = lib.getExe' lazyvim-light "lazyvim-light";

  # An LSP client can fail at shutdown. Check the completion message and
  # stderr because errors from an autocmd can bypass :messages.
  runProbe = bin: probe: marker: ''
    export PROBE_DIR="$TMPDIR/probe"
    mkdir "$PROBE_DIR"
    ${bin} -n --headless "+luafile ${probe}" > probe.log 2>&1 || true
    cat probe.log
    grep -aq "${marker}" probe.log \
      || { echo "${bin}: missing ${marker}"; exit 1; }
    if grep -aq -e "stack traceback" -e "Error executing" probe.log; then
      echo "${bin}: lua error during probe"; exit 1
    fi
  '';

  # The keymap test needs the main loop to process keyboard input.
  insertPath =
    name: bin:
    runEditor "insert-path-${name}" ''
      ${runProbe bin ./lazyvim-insert-path.lua "INSERT-PATH-OK"}
      touch "$out"
    '';

  grammars =
    name: bin: spec:
    runEditor "probe-${name}" ''
      # The editor must find the vimdoc parser after we remove the bundled parsers.
      ${bin} --headless \
        "+lua local ok,err=pcall(function() vim.cmd('help api') vim.treesitter.get_parser(0):parse() end) io.write(ok and 'HELP-TS-OK\n' or 'HELP-TS-FAIL: '..tostring(err)..'\n') vim.cmd('qa!')" \
        2>&1 | grep -a HELP-TS-OK \
        || { echo "${bin}: :help did not parse"; exit 1; }

      export PROBE_SPEC=${lib.escapeShellArg (builtins.toJSON spec)} PROBE_LAZYVIM=${bin}
      ${runProbe bin ./lazyvim-probe.lua "PROBE-OK"}
      sed -n 's/^PROBE-LANGS: //p' probe.log | tr ' ' '\n' | sort > "$out"
      test -s "$out" || { echo "${name}: probe reported no grammars"; exit 1; }
    '';

  fullGrammars = grammars "full" full {
    min_grammars = 60;
    absent_grammars = [ ];
    samples = curatedSamples ++ extraSamples;
    formats = generalFormats ++ [ nixFormat ] ++ markdownFormats;
    inherit spells;
  };

  lightGrammars = grammars "light" light {
    min_grammars = 20;
    absent_grammars = map (s: s.lang) extraSamples;
    samples = curatedSamples;
    formats = generalFormats;
    inherit spells;
  };

  # Name fragments of the tooling that must separate the two variants.
  # (No "dotnet": marksman's runtime rides inside its own store path —
  # see overlays/slim.nix — and the attach test proves it boots.)
  heavy = [
    "basedpyright"
    "markdown-preview"
    "pandoc-cli"
    "harper"
    "marksman"
  ];

  # Build residue that must appear in neither: npm dependency caches leaked
  # through node-gyp's config.gypi, and toolchains the editor stopped
  # bundling (projects bring their own through direnv). Linux-only: the
  # sweeps that remove it are the slim repacks (overlays/slim.nix), which
  # darwin hands back untouched — there the stock packages legitimately
  # carry npm caches, the full git and store pythons.
  residue = lib.optionals stdenv.hostPlatform.isLinux [
    "npm-deps"
    "rustc-bootstrap"
    "-rustc-"
    "cargo-"
    # The editor ships no interpreter runtimes: python came in through
    # node-gyp leftovers, full git and glib-dev; perl through full git.
    # `-perl-5`, not `perl-`: the tree-sitter perl grammar is legitimate.
    "python3-"
    "-perl-5"
    # git's translation machinery and contrib scripts (see runtime.nix).
    "gettext"
    "bash-interactive"
    # Spell files neovim can never load: 'encoding' is hardwired to utf-8.
    "latin1"
    # The full nodejs join and node's compiled-in build headers; the editor
    # ships the runtime node only (see nodejs-slim-runtime in the overlay).
    "corepack"
    "-npm"
    "-dev$"
    # rust-analyzer's wrapper would pin this stdlib-source fallback;
    # projects bring their own toolchain through direnv.
    "rust-lib-src"
  ];

  # One file per runtime that overlays/slim.nix rewires: jsonls runs
  # through vscode-langservers' binary wrappers around the stripped node,
  # vtsls and basedpyright are npm bundles re-pointed at it. Attaching
  # exercises the whole chain — lspconfig wiring, the wrapper PATH, and the
  # node those servers exec — where mere presence in the closure would not. For the two
  # servers whose packages are pruned hardest, attach is not enough: the
  # file carries a type error and the server must *diagnose* it, proving
  # vtsls still spawns tsserver from the kept typescript package and
  # basedpyright still reads its embedded typeshed.
  attach = [
    {
      ext = "json";
      text = ''{"name":"x"}'';
      server = "jsonls";
      diag = false;
    }
    {
      ext = "ts";
      text = ''const a: number = "wrong";'';
      server = "vtsls";
      diag = true;
    }
    {
      ext = "py";
      text = ''x: int = "wrong"'';
      server = "basedpyright";
      diag = true;
    }
    # marksman runs on the repacked, ICU-free dotnet runtime.
    {
      ext = "md";
      text = "# a heading";
      server = "marksman";
      diag = false;
    }
    # harper-ls is the single binary copied out of the harper package.
    {
      ext = "md";
      text = "# a heading";
      server = "harper_ls";
      diag = false;
    }
    # lua_ls runs with its addon/zh-cn metas pruned (see overlays/slim.nix).
    {
      ext = "lua";
      text = "local x = 1";
      server = "lua_ls";
      diag = false;
    }
  ];

  # Announce every attach; once the expected server arrives, either quit
  # (attach-only) or poll until it publishes a diagnostic. Time out loudly
  # (cq) rather than hang the build.
  #
  # An empty poll tick also rewrites line 1 with its own content. Neovim
  # pulls diagnostics (textDocument/diagnostic) and fires several pulls
  # around attach, cancelling the older ones — but it still dispatches the
  # response of a request it cancelled. pyright answers a cancelled pull
  # with an empty "full" report that carries the current resultId instead
  # of an error. The client stores the empty set and the resultId, so the
  # next pull sends that id as previousResultId and gets "unchanged" back:
  # the empty set becomes final. In the editor the next keystroke breaks
  # the trap; headless nothing does, and the run would idle into the
  # timeout. The byte-identical edit is that keystroke — its didChange
  # bumps the document version, which forces a fresh full report, and it
  # cannot add a diagnostic of its own.
  attachLua =
    { server, diag, ... }:
    "vim.api.nvim_create_autocmd('LspAttach',{callback=function(a)"
    + " local c=vim.lsp.get_client_by_id(a.data.client_id)"
    + " io.write('ATTACHED: '..c.name..'\\n')"
    + " if c.name=='${server}' then"
    + (
      if diag then
        " local t=vim.uv.new_timer() t:start(2000,2000,vim.schedule_wrap(function()"
        + " if #vim.diagnostic.get(a.buf)>0 then io.write('DIAGNOSED: ${server}\\n') t:stop() vim.cmd('qa!')"
        + " else vim.api.nvim_buf_set_lines(a.buf,0,1,false,vim.api.nvim_buf_get_lines(a.buf,0,1,false)) end end))"
      else
        " vim.schedule(function() vim.cmd('qa!') end)"
    )
    + " end end}); vim.defer_fn(function() io.write('no attach\\n') vim.cmd('cq') end, 240000)";

  servers = runEditor "servers" ''
    # A server can attach and still leave the buffer broken: LazyVim's go
    # extra once threw out of `LspAttach` reading capabilities blink.cmp
    # had not registered yet. So the run must also come back clean — a
    # traceback here is a plugin crashing, not a tool that is missing.
    ${lib.concatMapStringsSep "\n" (
      t:
      let
        want = if t.diag then "DIAGNOSED" else "ATTACHED";
      in
      ''
        printf '%s\n' ${lib.escapeShellArg t.text} > "$TMPDIR/attach.${t.ext}"
        ${full} -n --headless \
          ${lib.escapeShellArg "+lua ${attachLua t}"} \
          "+edit $TMPDIR/attach.${t.ext}" > "$TMPDIR/attach.log" 2>&1 || true
        cat "$TMPDIR/attach.log"
        grep -aq "${want}: ${t.server}" "$TMPDIR/attach.log" \
          || { echo "${t.server}: no '${want}' for attach.${t.ext}"; exit 1; }
        if grep -aq -e "stack traceback" -e "Error executing" "$TMPDIR/attach.log"; then
          echo "${t.server}: lua error while attaching to attach.${t.ext}"; exit 1
        fi
      ''
    ) attach}

    touch "$out"
  '';
in
runCommand "lazyvim-variants" { } ''
  test -e ${servers}
  test -e ${insertPath "full" full}
  test -e ${insertPath "light" light}

  only_light=$(comm -23 ${lightGrammars} ${fullGrammars})
  if [ -n "$only_light" ]; then
    echo "light build ships grammars the full build does not:"
    echo "$only_light"
    exit 1
  fi

  ${lib.concatMapStringsSep "\n" (p: ''
    grep -q -e ${lib.escapeShellArg p} ${fullClosure}/store-paths \
      || { echo "full build lost ${p}"; exit 1; }
    if grep -q -e ${lib.escapeShellArg p} ${lightClosure}/store-paths; then
      echo "light build gained ${p}"; exit 1
    fi
  '') heavy}

  # `-e` keeps grep from reading leading-dash fragments as options — an
  # error `if` would otherwise swallow, silently retiring the assertion.
  ${lib.concatMapStringsSep "\n" (p: ''
    for closure in ${fullClosure} ${lightClosure}; do
      if grep -q -e ${lib.escapeShellArg p} "$closure"/store-paths; then
        echo "build residue ${p} crept back in ($closure)"; exit 1
      fi
    done
  '') residue}

  touch $out
''
