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
    specialisation.writable.configuration.aldur.readOnlyHome.users = lib.mkForce { };
    imports = [
      self.nixosModules.default
      self.nixosModules.read-only-home
    ];
    systemd.services.home-manager-aldur.postStart = ''
      mkdir -p /home/aldur/Work
      echo managed > /home/aldur/managed-file
      echo activated > /home/aldur/Work/activation
    '';
    users.allowNoPasswordLogin = true;
    networking.useDHCP = false;
    users.users.tester.isNormalUser = true;
    users.users.plain.isNormalUser = true;
    aldur.readOnlyHome.users = {
      aldur = {
        interactive = true;
        state = [ "Work" ];
        temporary = [ ".scratch/nested" ];
      };
      tester.state = [ ".config/example" ];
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
        echo original > ~/old-file
        echo project > ~/Work/project
        fish -ic 'history append migrated-history; history save'
        nvim --headless +qa
        test -f ~/.local/state/nvim/shada/main.shada
    """))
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
        touch ~/.cache/nvim/probe
        zoxide add ~/Work
    """))
    assert project == machine.succeed("stat -c %d:%i /home/aldur/Work/project")
    machine.fail(run("aldur", "touch ~/.local/share/nvim/plugin"))
    machine.fail(run("aldur", "touch ~/.gnupg/gpg.conf"))
    machine.succeed(run("aldur", """
        test -w ~/.gnupg/private-keys-v1.d
        test -w ~/.local/state/lazygit
        gpg --batch --list-keys --with-colons | grep '^pub:'
        gpg-connect-agent /bye
    """))
    tmpfiles_log = machine.succeed("journalctl -b -t systemd-tmpfiles -o cat")
    assert "Duplicate line for path \"/run/managed-homes/disk/" not in tmpfiles_log and "fchmod() of /home/" not in tmpfiles_log, tmpfiles_log
    machine.succeed(run("plain", "echo kept > ~/probe"))
    machine.succeed(run("aldur", "touch ~/.scratch/nested/probe"))
    machine.fail(run("tester", "mkdir ~/Work"))
    machine.fail(run("tester", "mkdir -p ~/.local/state/fish"))
    for user in ["aldur", "tester"]:
        home = f"/home/{user}"
        machine.fail(f"mountpoint -q /run/managed-homes/view/{user}/Work")
        writable = ["Work", ".local/state/fish", ".scratch/nested"] if user == "aldur" else [".config/example"]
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
    machine.succeed(run("aldur", "grep -Fx activated ~/Work/activation"))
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
    machine.succeed(run("aldur", "grep -q saved-probe ~/.local/share/fish/fish_history"))
  '';
}
