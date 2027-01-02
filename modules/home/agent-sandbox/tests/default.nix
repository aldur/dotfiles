{ pkgs, lib }:
let
  mkWrapper = import ../package.nix { inherit pkgs lib; };
  managedHome = pkgs.runCommand "managed-agent-fixture" { } ''
    for agent in codex claude; do
      mkdir -p "$out/.$agent/skills/declared"
      echo managed > "$out/.$agent/skills/declared/SKILL.md"
    done
    echo 'model = "declared"' > "$out/.codex/config.toml"
    echo '{"theme":"declared"}' > "$out/.claude/settings.json"
    echo '{"mcpServers":{},"declared":true}' > "$out/.claude.json"
  '';
  wrapper = mkWrapper {
    # Filesystem and terminal fixtures have no external network or TUN device.
    network = "host";
    profiles =
      lib.genAttrs [ "claude" "codex" ] (name: {
        runtimeAllowlist = [ "allowed" ];
        extraDbusTalk = [ "org.example.Allowed" ];
        readOnlyPaths = [ "~/Reference notes" ];
        readWritePaths = [ "~/Shared code" ];
        inherit managedHome;
        stateKind = name;
        extraEnvironmentAllowlist = [ "PROFILE_VALUE" ];
      })
      // {
        agy.stateKind = "agy";
        docker.allowDocker = true;
        journal.allowJournal = true;
      };
  };

  storeWrapper = mkWrapper {
    allowOutboundNetwork = false;
  };
  storeInputs = [ storeWrapper pkgs.gitMinimal pkgs.python3 pkgs.nix.out pkgs.bash pkgs.coreutils ];
  closure = pkgs.closureInfo { rootPaths = storeInputs; };
  storeTest = pkgs.runCommand "agent-sandbox-store" {
    nativeBuildInputs = storeInputs ++ [ pkgs.bubblewrap ];
  } ''
    uid=$(id -u)
    mkdir -p home/check state/daemon-socket store
    # OverlayFS needs a single lower mount. Build inputs have separate mounts.
    xargs -a ${closure}/store-paths cp -a -t store
    cp ${./network.py} store/
    echo "tester:x:$uid:$(id -g)::/home/tester:/bin/sh" > passwd
    bwrap --unshare-pid --unshare-net --tmpfs / \
      --bind "$PWD/store" /nix/store --bind "$PWD/state" /nix/var/nix \
      --ro-bind "$PWD/passwd" /etc/passwd --bind "$PWD/home" /home/tester \
      --size ${toString (128 * 1024 * 1024 * 1024)} --tmpfs /home/tester/.cache/nix \
      --dir /home/pressure/check --size 536870912 --tmpfs /home/pressure/.cache/nix/agent-sandbox \
      --dev /dev --dev-bind /dev/null /dev/kvm --proc /proc --tmpfs /tmp --dir "/run/user/$uid" \
      --setenv XDG_RUNTIME_DIR "/run/user/$uid" --setenv HOME /home/tester --chdir /home/tester/check \
      -- ${pkgs.bash}/bin/bash -ec '
        nix-store --store /tmp/seed --load-db
        cp -r /tmp/seed/nix/var/nix/db /nix/var/nix/
        python3 ${./network.py} store ${lib.getExe storeWrapper}
      ' < ${closure}/registration
    touch "$out"
  '';

  seccompProbe = pkgs.runCommandCC "agent-seccomp-probe" { buildInputs = [ pkgs.libseccomp ]; } ''
    $CC -Wall -Wextra -Werror ${./seccomp.c} -lseccomp -o "$out"
  '';
  unavailableSeccomp =
    pkgs.runCommandCC "unavailable-seccomp.bpf"
      {
        buildInputs = [ pkgs.libseccomp ];
      }
      ''
        $CC -Wall -Wextra -Werror ${./unavailable-seccomp.c} -lseccomp -o generate-filter
        ./generate-filter > "$out"
      '';

  securityProbe = pkgs.replaceVars ./isolation.py {
    inherit seccompProbe;
    gpg = "${pkgs.gnupg}/bin/gpg";
    bash = "${pkgs.bash}/bin/bash";
  };

  probe = pkgs.writeShellScript "agent-sandbox-probe" ''
    set -euo pipefail
    test "$(id -u)" -ne 0
    test -z "''${SSH_AUTH_SOCK:-}"
    test ! -e "$HOME/.ssh/secret"
    test ! -e /persist/home/tester/.ssh/secret
    test ! -e /persist/home/tester/.local/share/fish/fish_history
    test ! -e /persist/home/tester/.config/fish/config.fish
    test ! -e /persist/system-state
    test ! -e /tmp/ssh-advertised/agent
    test ! -e /tmp/ssh-unadvertised/agent
    test ! -e "/tmp/tmux-$(id -u)/default"
    test ! -e "$XDG_RUNTIME_DIR/agent"
    test ! -e /tmp/host-marker
    test ! -e "$HOME/.local/share/fish/fish_history"
    test ! -e "$HOME/Unrelated/secret"
    test ! -e "$HOME/Work/outside/secret"
    test ! -e /etc/unrelated-secret
    test ! -e /var/lib/unrelated/secret
    test ! -e /nix/var/nix/unrelated-secret
    test "$(cat "$HOME/Reference notes/marker")" = reference
    if (echo changed > "$HOME/Reference notes/marker") 2>/dev/null; then
      echo 'configured reference path must stay read-only' >&2
      exit 1
    fi
    echo edited > "$HOME/Shared code/result"
    test "$(cat "$HOME/Extra reference/marker")" = reference
    echo edited > "$HOME/Extra output/result"
    test "$(cat "$HOME/Work/locked/marker")" = locked
    if (echo changed > "$HOME/Work/locked/marker") 2>/dev/null; then
      echo 'read-only mount must override the writable grant' >&2
      exit 1
    fi
    mkdir -p "$HOME/.$TEST_AGENT/sessions"
    echo session > "$HOME/.$TEST_AGENT/sessions/probe-session"
    test ! -e "$HOME/.$TEST_AGENT/bin/tool"
    test ! -e "$HOME/.config/fish/config.fish"
    test ! -e "$HOME/.local/bin/host-only"
    test ! -e "$HOME/.gitconfig"
    test ! -e "$HOME/.config/git/config"
    test ! -e "$HOME/.config/direnv/private"
    test "$(${lib.getExe pkgs.git} config --get core.hooksPath)" = /dev/null
    test "$(cat "$XDG_RUNTIME_DIR/allowed/marker")" = allowed
    test "$TMPDIR" = /tmp
    mktemp > /dev/null
    echo private > /tmp/host-marker
    echo private > "$HOME/.bashrc"
    echo edited > "$HOME/Work/result"
    ${pkgs.dbus}/bin/dbus-send --session --print-reply \
      --dest=org.freedesktop.DBus /org/freedesktop/DBus \
      org.freedesktop.DBus.ListNames > /dev/null
    ${pkgs.python3}/bin/python3 ${securityProbe}
  '';

  # Run only against synthetic files and sockets in an outer namespace.
  # The real wrapper must also work when SSH_AUTH_SOCK was already unset.
  fixtureRunner = pkgs.replaceVars ./integration.py {
    inherit probe seccompProbe unavailableSeccomp;
    libdrm = "${pkgs.libdrm}/lib/libdrm.so.2";
    python = "${pkgs.python3}/bin/python3";
    bash = "${pkgs.bash}/bin/bash";
    bwrap = "${pkgs.bubblewrap}/bin/bwrap";
    dbusTestTool = "${pkgs.dbus}/bin/dbus-test-tool";
    dbusSend = "${pkgs.dbus}/bin/dbus-send";
    accountTests = pkgs.replaceVars ./accounts.py {
      bwrap = "${pkgs.bubblewrap}/bin/bwrap";
    };
    metadataTests = pkgs.replaceVars ./metadata.py {
      bash = pkgs.runtimeShell;
      git = "${pkgs.git}/bin/git";
      launcher = "${../launch.py}";
      network = "${../network.py}";
    };
    dockerTests = "${./docker.py}";
    journalTests = pkgs.replaceVars ./journal.py {
      journalctl = "${pkgs.systemd}/bin/journalctl";
      journalRemote = "${pkgs.systemd}/lib/systemd/systemd-journal-remote";
    };
    direnvTests = pkgs.replaceVars ./direnv.py {
      direnv = lib.getExe pkgs.direnv;
      git = lib.getExe pkgs.git;
      bash = "${pkgs.bash}/bin/bash";
      stdlib = pkgs.writeText "direnvrc" (
        import ../../../shared/programs/direnv/stdlib.nix { inherit pkgs; }
      );
    };
  };
in
pkgs.runCommand "agent-sandbox-test"
  {
    passthru.tests.store = storeTest;
    nativeBuildInputs = [
      pkgs.bubblewrap
      pkgs.coreutils
      pkgs.dbus
      pkgs.python3
    ];
  }
  ''
    test -e ${storeTest}
    fixture=$PWD/present
    user_state=$fixture/persist/home/tester
    mkdir -p "$fixture/home/.local/share/direnv"
    mkdir -p "$fixture/home" "$user_state/.ssh" "$user_state/Work" \
      "$user_state/.local/share/fish" "$user_state/.config/fish"
    for dir in 'Reference notes' 'Extra reference' 'Shared code' 'Extra output' 'Other workspace' Unrelated; do
      mkdir -p "$fixture/home/$dir"
    done
    for agent in claude codex; do
      mkdir -p "$fixture/home/.$agent/bin"
      mkdir -p "$fixture/home/.$agent/skills/"{managed,local} "$fixture/home/.$agent/plugins"
      ln -s ${../../../../skills/writing-well/SKILL.md} "$fixture/home/.$agent/skills/managed/SKILL.md"
      echo local > "$fixture/home/.$agent/skills/local/SKILL.md"
      echo plugin > "$fixture/home/.$agent/plugins/fixture"
      echo fixture-auth > "$fixture/home/.$agent/auth"
      printf '#!${pkgs.bash}/bin/bash\nexit 0\n' > "$fixture/home/.$agent/bin/tool"
      chmod +x "$fixture/home/.$agent/bin/tool"
    done
    echo '{"token":"fixture"}' > "$fixture/home/.codex/auth.json"
    echo '{"token":"fixture"}' > "$fixture/home/.claude/.credentials.json"
    echo 'model = "fixture"' > "$fixture/home/.codex/config.toml"
    echo '{}' > "$fixture/home/.claude/settings.json"
    echo '{"mcpServers":{},"fixture":true}' > "$fixture/home/.claude.json"
    echo reference > "$fixture/home/Reference notes/marker"
    echo reference > "$fixture/home/Extra reference/marker"
    echo unrelated > "$fixture/home/Unrelated/secret"
    mkdir -p "$user_state/Work/locked"
    echo locked > "$user_state/Work/locked/marker"
    ln -s /home/tester/Unrelated "$user_state/Work/outside"
    ln -s / "$fixture/home/root-link"
    echo secret > "$user_state/.ssh/secret"
    mkdir -p "$fixture/home/.gnupg/private-keys-v1.d" "$fixture/home/Custom GPG"
    echo private-key-fixture > "$fixture/home/.gnupg/private-keys-v1.d/secret.key"
    echo custom-key-fixture > "$fixture/home/Custom GPG/secret.key"
    echo history > "$user_state/.local/share/fish/fish_history"
    echo config > "$user_state/.config/fish/config.fish"
    mkdir -p "$fixture/home/.local/bin" "$fixture/home/.config/"{git,direnv}
    echo private > "$fixture/home/.local/bin/host-only"
    touch "$fixture/home/.gitconfig" "$fixture/home/.config/git/config" "$fixture/home/.config/direnv/private"
    echo system > "$fixture/persist/system-state"
    uid=$(id -u)
    echo "tester:x:$uid:$(id -g)::/home/tester:${pkgs.bash}/bin/bash" > "$fixture/passwd"

    # writeArgcApplication installs completions from the same option annotations.
    test -s ${wrapper}/share/zsh/site-functions/_agent-sandbox

    # Completion runs outside the script's runtime PATH: argc need not be installed.
    ${pkgs.python3}/bin/python3 - <<'PY'
    import os, subprocess
    wrapper = "${lib.getExe wrapper}"
    help_result = subprocess.run([wrapper, "--help"], capture_output=True, text=True, check=True)
    for option in ["--profile", "--workspace", "--ro", "--rw", "--env", "--no-syd", "--git-write",
                   "--kvm", "--tun", "--vsock", "--gpu", "--docker", "--journal", "--hide", "--network"]:
        assert option in help_result.stdout + help_result.stderr, option
    for args in [[], ["--"], ["--profile", "codex"], ["--profile", "missing", "--", "true"]]:
        result = subprocess.run([wrapper, *args], capture_output=True)
        assert result.returncode != 0, args

    env = dict(os.environ, PATH='${
      lib.makeBinPath [
        wrapper
        pkgs.coreutils
      ]
    }')
    fish = subprocess.run([
        '${pkgs.fish}/bin/fish', '--no-config', '-c',
        'source ${wrapper}/share/fish/vendor_completions.d/agent-sandbox.fish; '
        'complete -C "agent-sandbox --work"',
    ], env=env, capture_output=True, text=True, check=True)
    assert '--workspace' in fish.stdout and not fish.stderr, (fish.stdout, fish.stderr)
    bash = subprocess.run([
        '${pkgs.bash}/bin/bash', '--noprofile', '--norc', '-c',
        'source ${wrapper}/share/bash-completion/completions/agent-sandbox.bash; '
        'COMP_LINE="agent-sandbox --work"; COMP_POINT=''${#COMP_LINE}; COMP_WORDBREAKS=" "; '
        '_argc_completer; printf "%s\\n" "''${COMPREPLY[@]}"',
    ], env=env, capture_output=True, text=True, check=True)
    assert '--workspace' in bash.stdout and not bash.stderr, (bash.stdout, bash.stderr)
    PY

    # Each run changes the home directory and the worktree.
    cp -a "$fixture" "$PWD/absent"
    ${seccompProbe} fixture > baseline.bpf
    pids=()
    for persistence in present absent; do
      fixture=$PWD/$persistence
      user_state=$fixture/persist/home/tester
      home=(--bind "$fixture/home" /home/tester)
      if [ "$persistence" = absent ]; then
        home=(--overlay-src "$fixture/home" --tmp-overlay /home/tester)
      fi
      args=(
        --unshare-pid
        --tmpfs /
        --ro-bind /nix/store /nix/store
        --ro-bind "$fixture/home/Unrelated/secret" /nix/var/nix/unrelated-secret
        --ro-bind "$fixture/passwd" /etc/passwd
        --ro-bind "$fixture/home/Unrelated/secret" /etc/unrelated-secret
        --ro-bind "$fixture/home/Unrelated/secret" /etc/static/unrelated-secret
        --ro-bind ${pkgs.cacert}/etc/ssl/certs /etc/static/ssl/certs
        --symlink /etc/static/ssl/certs/ca-bundle.crt /etc/ssl/certs/ca-bundle.crt
        --symlink /etc/static/ssl/certs/ca-bundle.crt /etc/ssl/certs/ca-certificates.crt
        --ro-bind "$fixture/home/Unrelated" /var/lib/unrelated
        --dev /dev
        --ro-bind "$fixture/home/Unrelated/secret" /dev/host-device
        --proc /proc
        --tmpfs /tmp
        --dir "/run/user/$uid"
        "''${home[@]}"
        --bind "$user_state/.ssh" /home/tester/.ssh
        --bind "$user_state/Work" /home/tester/Work
        --bind "$user_state/.local/share/fish" /home/tester/.local/share/fish
        --bind "$user_state/.config/fish" /home/tester/.config/fish
        --setenv HOME /home/tester
        --setenv XDG_RUNTIME_DIR "/run/user/$uid"
        --unsetenv XDG_DATA_HOME
        --chdir /home/tester/Work
      )
      if [ "$persistence" = present ]; then
        args+=(--bind "$fixture/persist" /persist)
        for agent in claude codex; do
          args+=(--bind "$fixture/home/.$agent" "/persist/home/tester/.$agent")
        done
        args+=(--bind "$fixture/home/.local/share/direnv" /persist/home/tester/.local/share/direnv)
      fi
      bwrap "''${args[@]}" --seccomp 3 3<baseline.bpf -- dbus-run-session \
        --config-file=${pkgs.dbus}/share/dbus-1/session.conf -- \
        python3 ${fixtureRunner} ${lib.getExe wrapper} &
      pids+=("$!")
    done
    for pid in "''${pids[@]}"; do
      wait "$pid"
    done
    touch "$out"
  ''
