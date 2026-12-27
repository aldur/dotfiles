final: prev: {
  lazygit = prev.lazygit.overrideAttrs (old: {
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ final.makeWrapper ];
    patches = (old.patches or [ ]) ++ [ ./lazygit-user-config-only.patch ];
    postPatch = (old.postPatch or "") + ''
      cp ${./lazygit-user-config-only_test.go} pkg/config/dotfiles_config_test.go
    '';
    doCheck = true;
    preCheck = (old.preCheck or "") + ''
      go test ./pkg/config
    '';
    postInstall = (old.postInstall or "") + ''
      # Wait 10 ms for more input after Escape.
      wrapProgram "$out/bin/lazygit" --set-default TCELL_ESCDELAY 10
    '';
  });
}
