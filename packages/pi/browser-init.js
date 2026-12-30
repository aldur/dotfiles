(() => {
  const swap = (brand) =>
    brand.startsWith("Headless") ? "Google Chrome" : brand;
  const data = navigator.userAgentData;
  if (data && data.brands.some((brand) => brand.brand.startsWith("Headless"))) {
    const proto = Object.getPrototypeOf(data);
    const brands = data.brands.map((brand) => ({
      brand: swap(brand.brand),
      version: brand.version,
    }));
    Object.defineProperty(proto, "brands", {
      configurable: true,
      get: () => brands,
    });
    const original = proto.getHighEntropyValues;
    proto.getHighEntropyValues = async (hints) => {
      const values = await original.call(data, hints);
      if (values.fullVersionList)
        values.fullVersionList = values.fullVersionList.map((brand) => ({
          brand: swap(brand.brand),
          version: brand.version,
        }));
      return values;
    };
  }
  if (!window.chrome) window.chrome = { runtime: {} };
  if (navigator.plugins.length === 0) {
    const mimes = [
      {
        type: "application/pdf",
        suffixes: "pdf",
        description: "Portable Document Format",
      },
      { type: "text/pdf", suffixes: "pdf", description: "Portable Document Format" },
    ];
    const names = [
      "PDF Viewer",
      "Chrome PDF Viewer",
      "Chromium PDF Viewer",
      "Microsoft Edge PDF Viewer",
      "WebKit built-in PDF",
    ];
    const list = (entries, key) => ({
      length: entries.length,
      item: (index) => entries[index] ?? null,
      namedItem: (name) => entries.find((entry) => key(entry) === name) ?? null,
      [Symbol.iterator]: entries[Symbol.iterator].bind(entries),
      ...Object.fromEntries(entries.map((entry, index) => [index, entry])),
    });
    const plugins = names.map((name) => ({
      name,
      filename: "internal-pdf-viewer",
      description: "Portable Document Format",
      ...list(mimes, (mime) => mime.type),
    }));
    for (const mime of mimes) mime.enabledPlugin = plugins[0];
    Object.defineProperty(navigator, "plugins", {
      configurable: true,
      get: () => list(plugins, (plugin) => plugin.name),
    });
    Object.defineProperty(navigator, "mimeTypes", {
      configurable: true,
      get: () => list(mimes, (mime) => mime.type),
    });
  }
})();
