home:
home.pkgs.lib.toShellVars {
  configured_system = home.pkgs.stdenv.hostPlatform.system;
  home_user = home.config.home.username;
  home_dir = home.config.home.homeDirectory;
  expected_git_name = home.config.programs.git.settings.user.name;
  expected_git_email = home.config.programs.git.settings.user.email;
  atuin_daemon = if home.config.programs.atuin.daemon.enable then "yes" else "no";
  bwrap = "${home.pkgs.bubblewrap}/bin/bwrap";
}
