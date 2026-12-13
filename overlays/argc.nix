# Provides writeArgcApplication, a wrapper around writeShellApplication
# that integrates argc for argument parsing and generates shell completions.
#
# Usage:
#   writeArgcApplication {
#     name = "my-script";
#     file = ./my-script.sh;  # or use `text = "..."` for inline scripts
#     runtimeInputs = [ someDep ];
#     version = "1.0.0";  # optional, defaults to the script hash
#   }
#
# Script requirements:
#   - Use argc comment annotations to define arguments:
#       # @describe Script description
#       # @arg input! Required positional argument
#       # @arg output Optional positional argument
#       # @option -v --verbose Enable verbose mode
#       # @flag -f --force Force operation
#
#   - Declare argc variables before eval to satisfy shellcheck:
#       declare argc_input argc_output argc_verbose argc_force
#       eval "$(argc --argc-eval "$0" "$@")"
#
#   - argc prefixes all variables with `argc_`. Flags become `argc_<name>`
#     with value 0 or 1. Options and args become `argc_<name>` with the value.
#
# See https://github.com/sigoden/argc for full documentation.

{ ... }:
final: prev: {
  writeArgcApplication =
    {
      name,
      text ? null,
      file ? null,
      runtimeInputs ? [ ],
      excludeShellChecks ? [ ],
      version ? null,
      meta ? { },
      passthru ? { },
    }:
    let
      # Set meta.mainProgram so lib.getExe works without a warning.
      meta' = {
        mainProgram = name;
      }
      // meta;
      # Access to passthru must not force the QEMU guest in the script text.
      rawSource =
        assert (text != null) != (file != null);
        if file != null then builtins.readFile file else text;
      # Use the script hash so unrelated Git commits do not cause Nix to
      # rebuild the script and rerun checks that depend on it.
      scriptVersion =
        if version != null then
          version
        else
          builtins.substring 0 12 (builtins.hashString "sha256" rawSource);
      # Inject @version before @describe (or at the start if no @describe).
      # The injected lines must start at column 0: argc only recognizes
      # unindented `# @...` directives.
      scriptSource =
        if builtins.match ".*# @version.*" rawSource != null then
          rawSource # Already has version
        else if builtins.match ".*# @describe.*" rawSource != null then
          builtins.replaceStrings [ "# @describe" ] [ "# @version ${scriptVersion}\n# @describe" ] rawSource
        else
          "# @version ${scriptVersion}\n" + rawSource;
      scriptFile = prev.writeText "${name}.sh" scriptSource;

      shellApp = prev.writeShellApplication {
        inherit name excludeShellChecks;
        meta = meta';
        runtimeInputs = [ final.argc ] ++ runtimeInputs;
        text = scriptSource;
      };
    in
    prev.stdenv.mkDerivation {
      inherit name passthru;
      version = scriptVersion;
      meta = meta';
      nativeBuildInputs = [ prev.installShellFiles ];
      buildCommand = ''
        mkdir -p $out
        cp -r ${shellApp}/* $out/

        installShellCompletion --cmd ${name} \
          --bash <(${final.argc}/bin/argc --argc-completions bash ${name} < ${scriptFile}) \
          --zsh <(${final.argc}/bin/argc --argc-completions zsh ${name} < ${scriptFile}) \
          --fish <(${final.argc}/bin/argc --argc-completions fish ${name} < ${scriptFile})

        # Completions run in the caller's shell, outside shellApp's PATH.
        substituteInPlace \
          $out/share/bash-completion/completions/${name}.bash \
          $out/share/zsh/site-functions/_${name} \
          $out/share/fish/vendor_completions.d/${name}.fish \
          --replace-fail 'argc --argc-compgen' '${final.argc}/bin/argc --argc-compgen'
      '';
    };
}
