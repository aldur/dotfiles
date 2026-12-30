{
  lib,
  writeText,
  writeShellApplication,
  playwright-lazy,
  playwright-driver,
  stdenv,
  coreutils,
}:
let
  # Keep the identity claims in sync with the pinned browser build.
  major = lib.versions.major
    playwright-driver.passthru.browsersJSON."chromium-headless-shell".browserVersion;

  isDarwin = stdenv.hostPlatform.isDarwin;
  uaPlatform =
    if isDarwin then "Macintosh; Intel Mac OS X 10_15_7"
    else "X11; Linux ${if stdenv.hostPlatform.isAarch64 then "aarch64" else "x86_64"}";
  chPlatform = if isDarwin then "\"macOS\"" else "\"Linux\"";
  # "Not.A/Brand" is Chromium's GREASE slot; it rotates between releases.
  secChUa = "\"Chromium\";v=\"${major}\", \"Not.A/Brand\";v=\"8\", \"Google Chrome\";v=\"${major}\"";

  # Runs in every page before page scripts. Hides what launch flags cannot:
  # the JS-readable user-agent data and the headless-shell plugin gaps.
  initScript = writeText "pi-browser-init.js" (builtins.readFile ./browser-init.js);

  config = writeText "pi-browser.json" (builtins.toJSON {
    browser = {
      launchOptions = {
        chromiumSandbox = true;
        timeout = 600000;
        # Playwright passes this switch by default; it sets navigator.webdriver.
        ignoreDefaultArgs = [ "--enable-automation" ];
        args = [ "--disable-blink-features=AutomationControlled" ];
      };
      initScript = [ initScript ];
      contextOptions = {
        acceptDownloads = true;
        viewport = {
          width = 1440;
          height = 900;
        };
        locale = "en-US";
        colorScheme = "light";
        # The headless shell announces itself as HeadlessChrome in both the
        # UA header and the low-entropy client hints; speak like desktop Chrome.
        userAgent = "Mozilla/5.0 (${uaPlatform}) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/${major}.0.0.0 Safari/537.36";
        extraHTTPHeaders = {
          "Sec-CH-UA" = secChUa;
          "Sec-CH-UA-Mobile" = "?0";
          "Sec-CH-UA-Platform" = chPlatform;
        };
      };
    };
  });
in
writeShellApplication {
  name = "pi-playwright-lazy";
  runtimeInputs = [ coreutils ];
  text = ''
    umask 077
    export PLAYWRIGHT_BROWSER_STATE_DIR="''${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/browser"
    # Playwright creates the directory on the first write. Discovery needs no workspace writes.
    output="$PWD/.pi-browser/worker-$(head -c 10 /dev/urandom | base32)"
    exec ${lib.getExe playwright-lazy} \
      --config ${config} --headless --isolated --output-dir "$output"
  '';
}
