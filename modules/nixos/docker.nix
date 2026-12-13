{
  virtualisation.docker = {
    rootless = {
      enable = true;
      setSocketVariable = true;
    };
  };

  # Rootless Docker needs both wrappers for user namespace mappings.
  security.wrappers = {
    newuidmap.enable = true;
    newgidmap.enable = true;
  };
}
