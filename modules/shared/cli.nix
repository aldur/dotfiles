{ pkgs, lib, ... }:
{
  environment.systemPackages = (import ./environment.nix { inherit pkgs lib; }).cli;
  environment.etc."tmux.conf".source = ./programs/tmux-minimal.conf;
}
