import { readdir } from "node:fs/promises";

const catalog = await Bun.file("catalog.json").json();
for (const provider of ["privatemode-ai", "nearai"]) {
  const directory = `providers/${provider}/models`;
  const models = catalog[provider]?.models;
  if (!models || !Object.keys(models).length) throw new Error(`Empty catalog for ${provider}`);

  for (const file of await readdir(directory)) {
    if (!file.endsWith(".toml")) continue;
    // The generator omits models that require the v2 API.
    if (Bun.TOML.parse(await Bun.file(`${directory}/${file}`).text()).v2_only) continue;
    const id = Buffer.from(file.slice(0, -5), "hex").toString("utf8");
    if (!models[id]) throw new Error(`Missing case-sensitive model ID: ${provider}/${id}`);
    if (provider === "privatemode-ai" && !models[id].limit?.context) {
      throw new Error(`Missing Privatemode context limit: ${id}`);
    }
  }
}
