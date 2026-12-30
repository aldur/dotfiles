{
  pkgs,
  lib,
  config,
  ...
}:
# age-based password store via passage (https://github.com/FiloSottile/passage),
# with public identity stubs and encrypted secrets baked into the Nix store.
let
  cfg = config.programs.aldur.secrets;

  # Read and validate before generating store files. Passing the paths to
  # runCommand would copy them into the store before its guard could run.
  # A key included in a flake source is already copied before module evaluation.
  identities = map (
    path:
    let
      text = builtins.readFile path;
      recipient = lib.findFirst builtins.isList null (builtins.split "(age1[a-z0-9]+)" text);
    in
    if lib.hasInfix "AGE-SECRET-KEY-" text then
      throw "secrets.nix: identities must contain public identity stubs, never plaintext age secret keys"
    else if cfg.recipientsFile == null && recipient == null then
      throw "secrets.nix: no 'age1...' recipient found in identity: ${toString path}"
    else
      {
        inherit text;
        recipient = builtins.head recipient;
      }
  ) cfg.identities;

  identitiesFile = pkgs.writeText "age-identities" (
    lib.concatMapStrings (identity: identity.text + "\n") identities
  );

  passageAge = pkgs.writeShellApplication {
    name = "passage-age";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
    ]
    ++ cfg.plugins;
    text =
      if lib.any (identity: lib.hasInfix "AGE-PLUGIN-YUBIKEY-" identity.text) identities then
        ''
          identities=${identitiesFile}
          age=${pkgs.age}/bin/age
        '' + builtins.readFile ./secrets/passage-age.sh
      else
        ''exec ${pkgs.age}/bin/age "$@"'';
  };

  recipientsFile =
    if cfg.recipientsFile != null then
      if cfg.extraRecipients != [ ] then
        throw "secrets.nix: use either recipientsFile or extraRecipients"
      else
        cfg.recipientsFile
    else
      let
        recipients = map (identity: identity.recipient) identities ++ cfg.extraRecipients;
      in
      if recipients == [ ] then
        throw "secrets.nix: no recipients derived — configure public identities or extraRecipients"
      else
        pkgs.writeText "age-recipients" (lib.concatMapStrings (recipient: recipient + "\n") recipients);

  # The default wrapper puts the full git on PATH. Use the git of the profile.
  # The clipboard tools pull in perl through xdg-utils. Pipe to tcopy instead
  # of `passage show -c`.
  passage = pkgs.passage.override {
    git = pkgs.gitMinimal-runtime;
    wl-clipboard = null;
    xclip = null;
  };

  passageDispatch = pkgs.writeShellApplication {
    name = "passage";
    runtimeInputs = [
      pkgs.age
      pkgs.gitMinimal-runtime
      pkgs.coreutils
    ]
    # On Darwin, passage encodes with `openssl base64`.
    ++ lib.optional pkgs.stdenv.hostPlatform.isDarwin pkgs.openssl
    ++ cfg.plugins;
    text = ''
      export PASSAGE_DIR=${cfg.store}
      export PASSAGE_IDENTITIES_FILE=${identitiesFile}
      export PASSAGE_AGE=${passageAge}/bin/passage-age

      passage_bin=${passage}/bin/passage
      store_relative=${lib.escapeShellArg cfg.writableStoreRelative}
      recipients=${recipientsFile}
    '' + builtins.readFile ./secrets/passage.sh;
  };

  # Keep passage's shipped completions/man; override only the entrypoint.
  passageWrapped = pkgs.symlinkJoin {
    name = "passage-wrapped";
    paths = [ passage ];
    postBuild = ''
      rm -f "$out/bin/passage"
      ln -s ${passageDispatch}/bin/passage "$out/bin/passage"
    '';
  };

  ghToken = pkgs.callPackage ../../packages/gh-token {
    inherit identitiesFile recipientsFile;
    ageCommand = "${passageAge}/bin/passage-age";
  };
in
{
  options.programs.aldur.secrets = {
    enable = lib.mkEnableOption "passage-backed secret store";

    identities = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      description = ''
        Identity files for decryption. Only connected YubiKeys are used.
        Without recipientsFile, encryption uses the first age recipient
        in each file and all extraRecipients.
        Use only public identity stubs. Keep plaintext keys outside
        the flake. Nix copies the flake to the store before evaluation.
      '';
      example = lib.literalExpression "[ ./secrets/yubikey-a ./secrets/yubikey-b ]";
    };

    recipientsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Complete age recipients file for new secrets. Use this to retain
        old identities for decryption only. Do not set extraRecipients.
      '';
    };

    extraRecipients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Additional age recipient strings appended to the auto-derived
        list (e.g., a colleague's public key, or a software backup key
        whose identity you don't carry on this host).
      '';
      example = lib.literalExpression ''[ "age1xyz..." ]'';
    };

    store = lib.mkOption {
      type = lib.types.path;
      description = ''
        Directory of `*.age` files. Exposed as passage's read-only store
        via `$PASSAGE_DIR`.
      '';
      example = lib.literalExpression "./secrets/store";
    };

    writableStoreRelative = lib.mkOption {
      type = lib.types.str;
      default = "secrets";
      description = ''
        Path relative to the git toplevel where `passage add` writes new
        `*.age` files. Should match the on-disk location whose contents
        end up in `store` after the next rebuild. Override if your flake
        layout uses a subdir (e.g., `"secrets/store"`).
      '';
    };

    plugins = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ pkgs.age-plugin-yubikey ];
      defaultText = lib.literalExpression "[ pkgs.age-plugin-yubikey ]";
      description = ''
        Age plugin packages put on PATH alongside passage. Each backend
        referenced by `identities` or `extraRecipients` needs its plugin
        available for age to encrypt to / decrypt with that backend.
      '';
      example = lib.literalExpression "[ pkgs.age-plugin-yubikey pkgs.age-plugin-se ]";
    };
  };

  config = lib.mkIf cfg.enable {
    programs.fish.functions.ghs = import ./fish/ghs.nix { inherit ghToken; };
    home.packages = [
      passageWrapped
      ghToken
      pkgs.gh
    ]
    ++ cfg.plugins;
  };
}
