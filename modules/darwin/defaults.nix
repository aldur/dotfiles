{ config, ... }: {
  power.sleep.display = 5;

  system.defaults = {
    dock.autohide = true;
    dock.autohide-delay = 0.0;
    dock.autohide-time-modifier = 0.15;
    dock.mru-spaces = false;

    finder.AppleShowAllExtensions = true;
    finder.FXEnableExtensionChangeWarning = true;

    finder.FXPreferredViewStyle = "clmv";

    screencapture.location = "${config.users.users.${config.mainUser}.home}/Documents/Screenshots";

    loginwindow.GuestEnabled = false;
    loginwindow.DisableConsoleAccess = true;

    screensaver.askForPassword = true;
    screensaver.askForPasswordDelay = 0;

    NSGlobalDomain.AppleInterfaceStyle = "Dark";
    NSGlobalDomain.InitialKeyRepeat = 10;
    NSGlobalDomain.KeyRepeat = 1;

    # ctrl+cmd to drag
    NSGlobalDomain.NSWindowShouldDragOnGesture = true;
    NSGlobalDomain.NSAutomaticWindowAnimationsEnabled = false;

    # Tap to click, no pressure needed
    trackpad.Clicking = true;
    NSGlobalDomain."com.apple.mouse.tapBehavior" = 1;

    trackpad.TrackpadThreeFingerDrag = true;

    menuExtraClock = {
      Show24Hour = true;
      ShowAMPM = false;
      ShowDate = 0;
      ShowDayOfWeek = true;
      ShowSeconds = false;
    };

    SoftwareUpdate.AutomaticallyInstallMacOSUpdates = true;

    CustomSystemPreferences = {
      "com.apple.desktopservices" = {
        # Avoid creating .DS_Store files on network or USB volumes
        DSDontWriteNetworkStores = true;
        DSDontWriteUSBStores = true;
      };
      "com.apple.AdLib" = { allowApplePersonalizedAdvertising = false; };
      "com.apple.SoftwareUpdate" = {
        AutomaticCheckEnabled = true;
        # Check for software updates daily, not just once per week
        ScheduleFrequency = 1;
        # Download newly available updates in background
        AutomaticDownload = 1;
        # Install System data files & security updates
        CriticalUpdateInstall = 1;
      };
      # Turn on app auto-update
      "com.apple.commerce".AutoUpdate = true;
    };
  };

  home-manager.users.${config.mainUser} = { lib, ... }: {
    # The screencapture preference does not create its destination directory.
    home.activation.createScreenshotDirectory = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      run mkdir -p ${lib.escapeShellArg config.system.defaults.screencapture.location}
    '';
  };
}
