{
  pkgs,
  inputs,
  pkgsUnstable,
  lib,
  config,
  ...
}@args:
let
  # Set the profile in extraSpecialArgs before Nix selects the modules.
  profile = args.profile or "workstation";
  full = profile != "minimal";
  managedHome = args.osConfig.aldur.readOnlyHome.users.${config.home.username}.enable or false;
  # The user manager and sshd must use the same path before the first login.
  authSocket =
    if managedHome then
      "/run/user/$(${pkgs.coreutils}/bin/id -u)/forwarded-ssh-agent"
    else
      "$HOME/.ssh/auth_sock";
  gpgKeys = pkgs.fetchurl {
    url = "https://github.com/aldur.gpg";
    sha256 = "sha256-x1H++Oqax/ZacnsTgurRFWI9I+/E7wb5pj8PXf7fhmw=";
  };

  # Keys anyone verifying signatures should trust, straight from the
  # `gh-signing-keys` flake input (see there for the refresh command).
  allowedSigners = pkgs.writeText "allowed_signers" (
    lib.concatMapStringsSep "\n" (k: ''${config.identity.email} namespaces="git" ${k.key}'') (
      builtins.fromJSON (builtins.readFile inputs.gh-signing-keys.outPath)
    )
  );

  gitSshKey = pkgs.writeShellScript "git-ssh-key" ''
    signers=$(git config --global --includes --path --get gpg.ssh.allowedSignersFile) || exit 1
    ssh-add -L | awk '
      FILENAME != "-" { keys[$3, $4] = 1; next }
      ($1, $2) in keys { print "key::" $1, $2; exit }
    ' "$signers" -
  '';

  # Keep these tools in sync with ../shared/programs/tmux.nix.
  tmuxTools = with pkgs; lib.optionals full [
    (lazygit-popup.override {
      lazygit = config.programs.lazygit.package;
      inherit (config.programs.lazygit) settings;
    })
    (lazyvim-popup.override {
      lazyvim-bin = if lazyvim-bin != null then lazyvim-bin else "lazyvim";
    })
    tmux-palette
    tmux-popup-session
    taskmd-ui
    taskmd-ui-popup
  ];

  customTools =
    with pkgs;
    [
      flake-lock-cooldown
      flatten-pdf
      fps
      gpg-encrypt
      git-verify-ssh
      lstrip
      nospace
      qr-encode
      shrink-pdf
      split-pdf
      tcopy
      totp-qr-decode
      trim
      watermark-pdf
    ]
    ++ tmuxTools
    # The Linux counterpart of the darwin `faraday` shell alias
    # (sandbox-exec based, see modules/darwin/home.nix).
    ++ lib.optionals stdenv.hostPlatform.isLinux [
      faraday
      usrbin
    ]
    ++ lib.optionals (
      config.programs.aldur.claude-code.enable
      || config.programs.aldur.codex.enable
      || config.programs.pi.enable
      || config.programs.aldur.antigravity.enable
    ) [ agent-log ];

  aldurs-tools = pkgs.callPackage ../../packages/aldurs-tools { tools = customTools; };

  workstation = config.programs.aldur.profile == "workstation";

  # Absolute path to the `lazyvim` binary, or null when no variant of it is
  # part of this configuration. The nixCats modules expose their built package
  # under `out.packages` (only populated while enabled); the sandboxed
  # `jailed-lazyvim` alternative ships the same binary via `home.packages`.
  lazyvim-bin =
    let
      package =
        if config.programs.aldur.lazyvim.enable or false then
          lib.attrByPath [ "out" "packages" "lazyvim" ] null config.programs.aldur.lazyvim
        else
          lib.findFirst (
            p: lib.getName p == "lazyvim" || lib.hasSuffix "-lazyvim-light" p.name
          ) null config.home.packages;
    in
    if package == null then
      null
    else if lib.hasSuffix "-lazyvim-light" package.name then
      lib.getExe package
    else
      lib.getExe' package "lazyvim";
in
{
  imports = [
    ../shared/options.nix
    ./agents
    ./llm.nix
    ../../packages/pi/home.nix
  ]
  ++ lib.optionals full [
    (import ../../packages/lazyvim/lazyvim.nix { inherit inputs pkgs pkgsUnstable; }).defaultHomeModule
    inputs.clipshare.homeManagerModules.default
    ./direnv.nix
    ./agent-sandbox
    ./agy
    ./claude
    ./codex
    ./manpager.nix
    ./nix_search.nix
    ./secrets.nix
    ./qemu-vm.nix
  ];
  _module.args.lazyvim-bin = lazyvim-bin;

  xdg.mime.enable = lib.mkIf (!full) (lib.mkDefault false);
  manual.manpages.enable = lib.mkIf (!full) (lib.mkDefault false);
  fonts.fontconfig.enable = lib.mkIf (!full) (lib.mkDefault false);

  home = {
    packages =
      # The workstation profile includes the custom tools.
      lib.optionals workstation (
        customTools
        ++ [
          aldurs-tools
          pkgs.ripgrep-all
          pkgs.universal-ctags
          pkgs.watch
        ]
      )
      ++ lib.optionals (!workstation) tmuxTools
      ++ [ pkgs.tree ]
      ++ lib.optionals full [
        pkgs.age
        pkgs.rig
        pkgs.totp-cli
        pkgs.moreutils
      ];

    file."Documents/Notes/.marksman.toml" = lib.mkIf workstation { text = ""; };

    # Keep a stable SSH_AUTH_SOCK across reconnects: each new sshd session
    # rewrites this symlink to the current forwarded socket, so existing
    # shells/tmux panes silently pick up the fresh socket without `fixssh`.
    file.".ssh/rc" = lib.mkIf full {
      executable = true;
      text = ''
        #!/bin/sh
        if [ -n "$SSH_AUTH_SOCK" ] && [ "$SSH_AUTH_SOCK" != "${authSocket}" ]; then
            ${pkgs.coreutils}/bin/ln -sfT -- "$SSH_AUTH_SOCK" "${authSocket}"
        fi
      '';
    };
  };

  # Cover external Go tools without enabling Home Manager's Go module.
  xdg.configFile."go/telemetry/mode" = lib.mkIf (
    pkgs.stdenv.hostPlatform.isLinux
    && !config.programs.go.enable
    && config.programs.go.telemetry.mode != null
  ) {
    text = "${config.programs.go.telemetry.mode} ${config.programs.go.telemetry.date}";
  };

  programs = {
    go.telemetry.mode = "off";

    fish = {
      enable = true;
      package = lib.mkIf (!full) (lib.mkDefault pkgs.fish-minimal);

      interactiveShellInit = ''
        set fish_greeting # Disable greeting
        set -g fish_key_bindings fish_hybrid_key_bindings

        # Inside an SSH session, point at the stable symlink that ~/.ssh/rc
        # keeps fresh. Falls through to whatever SSH_AUTH_SOCK was set to
        # (e.g. local yubikey-agent) if the symlink isn't a live socket.
        if set -q SSH_CONNECTION; and test -S "${authSocket}"
            set -gx SSH_AUTH_SOCK "${authSocket}"
        else if set -q TMUX; and not set -q SSH_AUTH_SOCK
            # Panes born under the linger-started tmux server (cold boot)
            # have no SSH context yet; adopt the symlink without a liveness
            # test — it resolves once a forwarded agent connects.
            set -gx SSH_AUTH_SOCK "${authSocket}"
        end

        # gw completions
        complete -c gw -l no-fetch -d "Skip fetching from origin"
        complete -c gw -f -a "(git branch -r --format='%(refname:short)' 2>/dev/null)"
      '';

      functions = {
        fish_hybrid_key_bindings = {
          description = "Vi-style bindings that inherit emacs-style bindings in all modes";
          body = ''
            for mode in default insert visual
                fish_default_key_bindings -M $mode
            end
            fish_vi_key_bindings --no-erase

            # https://github.com/fish-shell/fish-shell/issues/11082
            bind -M insert ctrl-n down-or-search
          '';
        };

        pyshell = {
          description = "Launch a nix shell with Python packages";
          body = ''
            if test (count $argv) -eq 0
                echo "Usage: pyshell <package1> [package2] ..."
                return 1
            end

            set -l packages (string join " " $argv)
            nix-shell -p "python3.withPackages (ps: with ps; [ $packages ])" --run "$SHELL"
          '';
        };

        gw = import ./fish/gw.nix { inherit pkgs; };

        gbrowse = {
          description = "Print browse URLs for the current branch on each remote";
          body = ''
            set branch (git branch --show-current)
            set remotes (git remote)

            if test -z "$remotes"
                echo "No remotes found"
                return 1
            end

            # This is a local branch name, even when it happens to begin with
            # a remote name. Escape characters such as # so the browser does
            # not interpret part of the ref as a URL fragment.
            set branch_url (string escape --style=url -- "$branch")

            for remote in $remotes
                set remote_url (git remote get-url $remote 2>/dev/null)
                set url (echo "$remote_url" \
                    | sed 's/^ssh:\/\/[^@]*@/https:\/\//' \
                    | sed 's/^[^@]*@\([^:]*\):/https:\/\/\1\//' \
                    | sed 's/\.git$//')

                set branch_path "tree"
                if echo "$remote_url" | grep -qi "forgejo"
                    set branch_path "src/branch"
                end

                set full_url "$url/$branch_path/$branch_url"
                printf "%s\t\033]8;;%s\033\134%s\033]8;;\033\134\n" "$remote" "$full_url" "$full_url"
            end
          '';
        };

        tmux-move-windows = {
          description = "Move all windows from one tmux session into another";
          body = ''
            if test (count $argv) -ne 2
                echo "Usage: tmux-move-windows <source-session> <target-session>"
                return 1
            end

            set -l src $argv[1]
            set -l dst $argv[2]

            # Trailing colon on -t ensures tmux interprets it as a session
            # and auto-assigns the window index (avoids index collisions).
            tmux list-windows -t "$src" -F '#I' | while read win
                tmux move-window -s "$src:$win" -t "$dst:"
            end
          '';
        };

        ssh-forward = {
          description = "Start local SSH port forwarding to a remote host";
          body = ''
            if test (count $argv) -lt 2
                echo "Usage: ssh-forward <host> <port> [<port>...]"
                echo "       Each <port> is either <remote_port> or <local_port>:<remote_port>"
                return 1
            end

            set -l host $argv[1]
            set -l forwards
            for port in $argv[2..-1]
                if string match -qr : -- $port
                    set -l parts (string split -m 1 : -- $port)
                    set -a forwards -L "$parts[1]:localhost:$parts[2]"
                else
                    set -a forwards -L "$port:localhost:$port"
                end
            end

            ssh -N $forwards "$host"
          '';
        };

      };

    };

    bat = {
      enable = true;
      # CLI flags override these defaults, e.g. bat --style=full --paging=auto file.py
      # or bat --style=numbers file.py. Use --no-config to ignore the config entirely.
      config = {
        style = "plain";
        paging = "never";
        wrap = "never";
        tabs = "0";
      };
    };

    # `z` directory-jump command (zoxide's default fish integration).
    zoxide.enable = true;

    pet.enable = full;

    nh.enable = full;

    man.enable = lib.mkIf (!full) (lib.mkDefault false);

    lazygit = {
      enable = full;
      enableFishIntegration = true;

      settings = {
        disableStartupPopups = true;

        git = {
          autoFetch = false;
          # We use gpg signing, so this enables rewords below HEAD, etc
          overrideGpg = true;
        };
        customCommands = [
          {
            key = "X";
            context = "commits, subCommits";
            description = "Show commit signature";
            command = "git show --no-patch --show-signature {{.SelectedCommit.Hash}}";
            output = "popup";
          }
        ];
        gui = {
          skipAmendWarning = true;
          nerdFontsVersion = "3";
        };

        os =
          # `e` should open our wrapped nvim, when this configuration has it.
          # These mirror lazygit's built-in "nvim" editPreset with the binary
          # swapped; lazygit quotes {{filename}} itself, and editInTerminal
          # suspends lazygit while nvim runs.
          lib.optionalAttrs (lazyvim-bin != null) {
            edit = "${lazyvim-bin} -- {{filename}}";
            editAtLine = "${lazyvim-bin} +{{line}} -- {{filename}}";
            editAtLineAndWait = "${lazyvim-bin} +{{line}} -- {{filename}}";
            openDirInEditor = "${lazyvim-bin} -- {{dir}}";
            editInTerminal = true;
          }
          //
            # Use tcopy over SSH. Darwin uses pbcopy.
            lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
              copyToClipboardCmd = "${lib.getExe pkgs.tcopy} -- {{text}}";
            };
      };
    };

    difftastic = {
      enable = workstation;
      git.enable = false;
    };

    git = {
      enable = true;

      # The same git the editor ships (overlays/slim.nix), so one copy
      # serves both. Nothing here needs what full git adds: send-email
      # (perl), git-p4 (python), `grep -P` (pcre2), osxkeychain — remotes
      # are ssh and signing is ssh-based.
      package = pkgs.gitMinimal-runtime;

      settings = lib.recursiveUpdate (import ../shared/programs/git.nix) (
        {
          user = {
            name = config.identity.githubUser;
            inherit (config.identity) email;
          };

        }
        // lib.optionalAttrs full {
          commit.verbose = true;
          commit.gpgsign = true;
          tag.gpgsign = true;
          tag.forceSignAnnotated = true;

          gpg = {
            format = "ssh";
            ssh.allowedSignersFile = "${allowedSigners}";

            ssh.defaultKeyCommand = lib.mkDefault "${gitSshKey}";
          };
        }
        // lib.optionalAttrs workstation {
          # difftastic as difftool only (not diff.external, which breaks fugitive)
          diff.tool = "difftastic";
          difftool.difftastic.cmd = ''difft "$MERGED" "$LOCAL" "abcdef1" "100644" "$REMOTE" "abcdef2" "100644"'';
          pager.difftool = true;
        }
      );
    };

    # Let Home Manager install and manage itself.
    home-manager.enable = full;

    atuin = {
      enable = workstation;
      settings = {
        enter_accept = false;
        update_check = false;
      };
    };

    fzf =
      let
        fd = lib.getExe pkgs.fd;
        sed = lib.getExe pkgs.gnused;
      in
      {
        enable = true;
        historyWidget.fish.command = lib.mkIf config.programs.atuin.enable "";
        # home-manager puts this raw inside `export FZF_CTRL_T_COMMAND="..."`.
        # Escape the inner quotes and `$dir`, or the pipes leak out as
        # shell operators and break `hm-session-vars` at source time.
        fileWidget.command = "${fd} --hidden --follow --no-require-git --exclude .git --exclude .direnv . \\\"\\$dir\\\" | ${sed} 's|^\\./||'";
      };

    tmux = (import ../shared/programs/tmux.nix { inherit lib full; }) // {
      enable = true;
    };

    gpg = {
      enable = full;
      scdaemonSettings = {
        # https://blog.apdu.fr/posts/2024/12/gnupg-and-pcsc-conflicts-episode-3/
        pcsc-shared = true;

        # https://support.yubico.com/s/article/Resolving-GPGs-CCID-conflicts
        disable-ccid = true;
      };
      publicKeys = lib.optionals full [
        {
          source = "${gpgKeys}";
          trust = "ultimate";
        }
      ];
    };
  }
  // lib.optionalAttrs full { clipshare.enable = workstation; };

  # Decryption also needs the public key. Keep the old trust database and settings out of the view.
  home.activation.checkGpgTrust = lib.mkIf (managedHome && config.programs.gpg.enable) (
    let
      gpg = "${config.programs.gpg.package}/bin/gpg";
    in
    lib.hm.dag.entryAfter [ "importGpgKeys" ] ''
      for ring in /run/managed-home-gnupg/pubring.{kbx,gpg}; do
        if [[ -f $ring && ! -L $ring && -s $ring ]]; then
          keys=$(run ${gpg} --batch --no-options --no-default-keyring --keyring "$ring" --armor --export)
          if [[ -n $keys ]]; then
            run ${gpg} --batch --quiet --import <<< "$keys"
          fi
          unset keys
        fi
      done
      run ${gpg} --batch --check-trustdb
    ''
  );

  # NOTE: Pinentry configured by each respective module
  services.gpg-agent.enable = full;

  home.shellAliases = {
    gst = "git status";
    gp = "git push";
    gc = "git commit";
    ta = "tmux new-session -A -s main";
    tls = "tmux ls";
  }
  // lib.optionalAttrs workstation {
    gd = "git -c diff.external=difft diff";
    gdl = "git -c diff.external=difft log -p --ext-diff";
    gds = "git -c diff.external=difft show --ext-diff";
  }
  //
    # Linux mirror of the darwin `sandbox` alias (see
    # modules/darwin/home.nix): no network, personal directories hidden.
    # `faraday --mask` skips directories that don't exist on this machine.
    lib.optionalAttrs (workstation && pkgs.stdenv.hostPlatform.isLinux) {
      sandbox = "faraday --mask ~/Documents --mask ~/Desktop --mask ~/Developer --mask ~/Movies --mask ~/Music --mask ~/Pictures";
    }
  // lib.optionalAttrs (lazyvim-bin != null) {
    lv = baseNameOf lazyvim-bin;
  };
}
