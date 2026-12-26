{
  self,
  inputs,
  pkgs,
}:
(import (pkgs.path + "/nixos/lib") { inherit (pkgs) lib; }).runTest {
  hostPkgs = pkgs;
  name = "read-only-home";
  node.specialArgs = { inherit inputs; };
  nodes.machine = { lib, ... }: {
    specialisation.writable.configuration = {
      aldur.readOnlyHome.users = lib.mkForce { aldur.enable = false; };
      systemd.tmpfiles.rules = map (name: "d /home/${name} 0700 ${name} users -") [ "aldur" "plain" "tester" ];
    };
    imports = [
      self.nixosModules.default
      self.nixosModules.read-only-home
    ];
    systemd.services.home-manager-aldur.postStart = ''
      mkdir -p /home/aldur/Work
      echo managed > /home/aldur/managed-file
      echo activated > /home/aldur/Work/activation
      mkdir -p /home/aldur/.cache/nvim
      echo managed > /home/aldur/.cache/nvim/activation
    '';
    system.switch.enable = true;
    users.allowNoPasswordLogin = true;
    networking.useDHCP = false;
    users.users.tester.isNormalUser = true;
    users.users.plain.isNormalUser = true;
    aldur.readOnlyHome.users = {
      aldur = {
        enable = true;
        state = [ "Work" ];
      };
      tester = {
        enable = true;
        state = [ ".config/example" ];
      };
      plain.state = [ "Work" ];
    };
    virtualisation.emptyDiskImages = [ 256 ];
    virtualisation.fileSystems."/home" = {
      fsType = "ext4";
      device = "/dev/vdb";
      autoFormat = true;
    };
    virtualisation.memorySize = 2048;
  };
  testScript = { nodes, ... }: ''
    import os
    import shlex

    writable_boot = "init=${nodes.machine.system.build.toplevel}/specialisation/writable/init"

    def run(user, script):
        return (f"runuser -u {user} -- env PATH=/etc/profiles/per-user/{user}/bin:/run/current-system/sw/bin "
                f"bash -ec {shlex.quote(script)}")

    os.environ["QEMU_KERNEL_PARAMS"] = writable_boot
    machine.start()
    machine.wait_for_unit("home-manager-aldur.service")
    machine.succeed(run("aldur", """
        set -eu
        SSH_AUTH_SOCK=/tmp/old-socket sh ~/.ssh/rc
        test "$(readlink ~/.ssh/auth_sock)" = /tmp/old-socket
        echo original > ~/old-file
        echo project > ~/Work/project
        echo original > ~/.cache/nvim/old
        gpg --batch --no-default-keyring --keyring ~/.gnupg/empty.kbx --list-keys
        mv ~/.gnupg/empty.kbx ~/.gnupg/pubring.gpg
        gpg --batch --pinentry-mode loopback --passphrase "" --quick-generate-key migration@example.invalid rsa2048 encr 0
        echo migrated | gpg --batch --trust-model always --encrypt -r migration@example.invalid > ~/Work/migrated.gpg
        fish -ic 'history append migrated-history; history save'
        nvim --headless +qa
        test -f ~/.local/state/nvim/shada/main.shada
    """))
    target = "${nodes.machine.system.build.toplevel}"
    check = f"{target}/check-managed-homes"
    with subtest("Check the existing home before a boot migration"):
        assert "/home/aldur/old-file" in machine.succeed(check)
        machine.succeed("cd /home/aldur && mv Work saved && ln -s saved Work")
        machine.fail(check)
        status, switch_output = machine.execute(f"{target}/bin/switch-to-configuration boot 2>&1")
        assert status and "Expected a directory at /home/aldur/Work" in switch_output, switch_output
        machine.succeed("cd /home/aldur && unlink Work && touch Work")
        machine.fail(check)
        machine.succeed("cd /home/aldur && rm Work && mv saved Work && mount -t tmpfs tmpfs Work")
        machine.fail(check)
        machine.succeed("umount /home/aldur/Work")
        machine.succeed(check)
        status, switch_output = machine.execute(f"{target}/bin/switch-to-configuration test 2>&1")
        assert status and "Pre-switch check 'managedHomes' failed" in switch_output, switch_output
        machine.succeed(run("aldur", "touch ~/still-writable"))
    project = machine.succeed("stat -c %d:%i /home/aldur/Work/project")
    machine.shutdown()
    del os.environ["QEMU_KERNEL_PARAMS"]
    machine.start(allow_reboot=True)
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("home-manager-aldur.service")
    machine.succeed(run("aldur", """
        set -eu
        test ! -e ~/old-file
        grep -Fx project ~/Work/project
        grep -q migrated-history ~/.local/share/fish/fish_history
        test -f ~/.local/state/nvim/shada/main.shada
        nvim --headless +qa
        test ! -e ~/.cache/nvim/old
        grep -Fx managed ~/.cache/nvim/activation
        dd if=/dev/zero of=$HOME/.cache/nvim/probe bs=1M count=32 conv=fsync
        zoxide add ~/Work
    """))
    with subtest("Check a managed home and block a live rollback"):
        machine.succeed(check)
        machine.succeed(f"{target}/bin/switch-to-configuration check")
        status, switch_output = machine.execute(f"{target}/specialisation/writable/bin/switch-to-configuration test 2>&1")
        assert status and "managedHomes" in switch_output and "Pre-switch checks failed" in switch_output, switch_output
        machine.fail(run("aldur", "touch ~/still-writable"))
    assert project == machine.succeed("stat -c %d:%i /home/aldur/Work/project")
    with subtest("Caches use disk and runtime files use tmpfs"):
        def device(path):
            return machine.succeed(f"stat -c %d {path}").strip()

        disk = device("/var/cache")
        ram = device("/run")
        assert disk != ram
        for path in [".cache/nix", ".cache/nvim/probe"]:
            assert device(f"/home/aldur/{path}") == disk
        for path in [".cache/gnupg", ".ssh/agent", ".local/share/direnv"]:
            assert device(f"/home/aldur/{path}") == ram
        machine.fail(run("aldur", "ls /var/cache/managed-homes"))
        machine.fail(run("tester", "touch /home/aldur/.cache/nvim/probe"))
    machine.fail(run("aldur", "touch ~/.local/share/nvim/plugin"))
    machine.fail(run("aldur", "touch ~/.gnupg/gpg.conf"))
    machine.succeed(run("aldur", """
        set -eo pipefail
        test "$(stat -c %a ~/.gnupg)" = 700
        test -w ~/.gnupg/private-keys-v1.d
        test -w ~/.local/state/lazygit
        gpg --batch --list-keys --with-colons | grep '^pub:'
        test ! -f /run/managed-home-gnupg/pubring.kbx
        gpg --batch --decrypt ~/Work/migrated.gpg | grep -Fx migrated
        echo example | gpg-encrypt > ~/Work/example.asc
        grep 'BEGIN PGP MESSAGE' ~/Work/example.asc
        test -s ~/.cache/gnupg/random_seed
        test ! -w ~/.gnupg/trustdb.gpg
        gpg-connect-agent /bye
    """))
    machine.succeed("test $(stat -c %a /run/managed-homes) = 700")
    with subtest("Reject a symbolic link in an existing state path"):
        root = "/run/managed-homes/disk/tester"
        check = "systemd-analyze condition --unit=prepare-managed-homes.service"
        machine.succeed(check)
        machine.succeed(f"cd {root} && mv .config saved && ln -s saved .config")
        machine.fail(check)
        machine.succeed(f"cd {root} && unlink .config && mv saved .config")
        machine.succeed(check)
    machine.succeed(run("plain", "echo kept > ~/probe"))
    machine.succeed(run("aldur", "touch ~/.ssh/agent/probe"))
    machine.fail(run("tester", "mkdir ~/Work"))
    machine.fail(run("tester", "mkdir -p ~/.local/state/fish"))
    for user in ["aldur", "tester"]:
        home = f"/home/{user}"
        machine.fail(f"mountpoint -q /run/managed-homes/view/{user}/Work")
        writable = ["Work", ".local/state/fish", ".ssh/agent"] if user == "aldur" else [".config/example"]
        for path, mode in [(home, "ro")] + [(home + "/" + directory, "rw") for directory in writable]:
            flags = machine.succeed(f"findmnt -n -M {path} -o VFS-OPTIONS").strip().split(",")
            assert {mode, "nodev", "nosuid"}.issubset(flags), (path, flags)
        for path in ["probe", ".ssh/probe", ".config/autostart/probe", ".local/bin/probe",
                     ".config/systemd/user/probe", ".config/fish/conf.d/probe",
                     ".local/share/systemd/user/probe", ".local/share/fish/vendor_conf.d/probe"]:
            machine.fail(run(user, f"mkdir -p ~/{path}"))
        machine.fail(run(user, "ls /run/managed-homes"))
        machine.fail(run(user, f"ls /run/managed-homes/disk/{user}"))
        machine.fail(run(user, "touch ~/.cache/fish/generated_completions/probe"))
    machine.fail(run("aldur", "mv ~/.local ~/Work/local"))
    machine.succeed(run("aldur", """
        echo kept > ~/Work/probe
        fish -ic 'history append saved-probe; history save'
        grep -q saved-probe ~/.local/share/fish/fish_history
    """))
    machine.fail(run("tester", "touch /home/aldur/Work/probe"))
    machine.succeed("systemctl start user@1000.service")
    machine.succeed(run("aldur", "touch ~/.local/state/nvim/probe"))
    machine.succeed(run("tester", "touch ~/.config/example/state"))
    machine.succeed(run("aldur", """
        cd ~/Work
        echo 'export TEST_APPROVAL=1' > .envrc
        direnv allow
        direnv exec . printenv TEST_APPROVAL | grep -Fx 1
        touch ~/.local/share/direnv/temporary
        SSH_AUTH_SOCK=/tmp/test-socket sh ~/.ssh/rc
        test "$(readlink /run/user/$(id -u)/forwarded-ssh-agent)" = /tmp/test-socket
        agent-sandbox -- bash -ec 'touch ~/scratch; touch output'
        test -f output
        test ! -e ~/scratch
        test -f ~/.config/fish/config.fish
        if mv ~/.config/fish/config.fish ~/Work/config.fish; then exit 1; fi
    """))
    machine.succeed("/run/current-system/activate")
    assert project == machine.succeed("stat -c %d:%i /home/aldur/Work/project")
    machine.succeed(run("aldur", "rm ~/Work/activation"))
    machine.succeed("systemctl restart home-manager-aldur.service")
    machine.succeed(run("aldur", "gpg-connect-agent /bye"))
    agent_log = machine.succeed("journalctl -b -t gpg-agent -o cat")
    assert "Read-only file system" not in agent_log, agent_log
    machine.succeed(run("aldur", "grep -Fx activated ~/Work/activation && test -s ~/.cache/nvim/probe"))
    machine.succeed(run("aldur", "grep -Fx managed ~/managed-file"))
    machine.fail(run("aldur", "echo changed > ~/managed-file"))
    machine.fail(run("aldur", "rm ~/managed-file"))
    machine.succeed(run("aldur", "fish -lc 'functions -q gw'"))
    machine.succeed("touch /run/managed-homes/view/aldur/transient", "test -e /home/aldur/transient")
    machine.reboot()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("home-manager-aldur.service")
    machine.succeed("test ! -e /home/aldur/.local/share/direnv/temporary")
    machine.fail(run("aldur", "cd ~/Work && direnv exec . true"))
    machine.succeed("test ! -e /home/aldur/transient", "test -f /home/tester/.config/example/state")
    machine.succeed(run("plain", "grep -Fx kept ~/probe"))
    machine.succeed(run("aldur", "grep -Fx kept ~/Work/probe; grep -q saved-probe ~/.local/share/fish/fish_history"))
    for user in ["aldur", "tester"]:
        machine.fail(run(user, "touch ~/probe"))
    machine.succeed(run("aldur", "test ! -e ~/.cache/nvim/probe && zoxide query Work"))
    machine.shutdown()
    os.environ["QEMU_KERNEL_PARAMS"] = writable_boot
    machine.start()
    machine.wait_for_unit("home-manager-aldur.service")
    machine.succeed(run("aldur", "grep -Fx original ~/old-file && grep -Fx kept ~/Work/probe && touch ~/writable"))
    machine.succeed(run("aldur", "grep -Fx original ~/.cache/nvim/old"))
    machine.succeed(run("aldur", "grep -q saved-probe ~/.local/share/fish/fish_history"))
  '';
}
