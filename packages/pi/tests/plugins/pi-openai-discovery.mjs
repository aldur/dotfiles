import assert from "node:assert/strict";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { test } from "node:test";

const [extensionPath, piRoot] = process.argv.slice(2);
const { default: extension } = await import(pathToFileURL(extensionPath));
const aiRoot = join(piRoot, "node_modules/@earendil-works/pi-ai/dist");
const { getSupportedThinkingLevels } = await import(pathToFileURL(join(aiRoot, "models.js")));
const { streamSimple } = await import(pathToFileURL(join(aiRoot, "api/openai-completions.js")));

async function setup(t, rows, { profile = "privatemode-ai", status = 200, argv = [], baseUrl = "http://localhost:8080/v1/" } = {}) {
  const env = { ...process.env };
  const prevArgv = process.argv;
  t.after(() => {
    process.argv = prevArgv;
    for (const key of ["PI_OPENAI_BASE_URL", "PI_OPENAI_API_KEY", "PI_OPENAI_PROFILE"]) {
      if (env[key] === undefined) delete process.env[key]; else process.env[key] = env[key];
    }
  });
  process.argv = ["node", "pi", ...argv];
  if (baseUrl === undefined) delete process.env.PI_OPENAI_BASE_URL; else process.env.PI_OPENAI_BASE_URL = baseUrl;
  process.env.PI_OPENAI_API_KEY = "test-key";
  process.env.PI_OPENAI_PROFILE = profile;
  const registrations = [];
  const events = new Map();
  const flags = new Map();
  const requests = [];
  let result = { rows, status };
  t.mock.method(console, "warn", () => {});
  t.mock.method(globalThis, "fetch", async (url, init) => {
    requests.push({ url, init });
    return Response.json({ data: result.rows }, { status: result.status });
  });
  await extension({
    registerFlag: (name, options) => flags.set(name, options),
    registerProvider: (id, provider) => registrations.push({ id, ...provider }),
    on: (name, fn) => events.set(name, fn),
  });
  return { flags, registrations, requests, emit: (text) => events.get("input")({ text }), setResult: (rows, status) => { result = { rows, status }; } };
}

async function payload(model, level) {
  let body;
  await streamSimple({ ...model, provider: "openai-compatible", api: "openai-completions", baseUrl: "http://localhost:8080/v1" },
    { messages: [{ role: "user", content: "test", timestamp: 0 }] }, {
      apiKey: "test", reasoning: level === "off" ? undefined : level,
      onPayload: (value) => { body = value; throw new Error("captured"); },
    }).result();
  return body;
}

test("full catalog is not loaded by default and flag is always registered", async (t) => {
  const disabled = await setup(t, [], { baseUrl: undefined });
  assert.equal(disabled.flags.get("full-model-catalog")?.type, "boolean");
  assert.equal(disabled.registrations.length, 0);

  const withoutFlag = await setup(t, [{ id: "glm-5.3-flash", tasks: ["generate", "tool_calling", "vision"] }]);
  assert.equal(withoutFlag.registrations[0].models[0].contextWindow, 8192);

  const afterSeparator = await setup(t, [{ id: "glm-5.3-flash", tasks: ["generate", "tool_calling", "vision"] }], {
    argv: ["--", "--full-model-catalog"],
  });
  assert.equal(afterSeparator.registrations[0].models[0].contextWindow, 8192);
});

test("Privatemode discovery combines its catalog and model tasks with --full-model-catalog", async (t) => {
  const h = await setup(t, [
    { id: "glm-5.3-flash", tasks: ["generate", "tool_calling", "vision"] },
    { id: "qwen3-embedding-4b", tasks: ["embed"] },
  ], { argv: ["--full-model-catalog"] });
  assert.equal(h.requests[0].url, "http://localhost:8080/v1/models");
  assert.equal(h.requests[0].init.headers.Authorization, "Bearer test-key");
  assert.equal(h.registrations.length, 1);
  const [model] = h.registrations[0].models;
  assert.equal(h.registrations[0].models.length, 1);
  assert.equal(model.contextWindow, 1000000);
  assert.equal(model.maxTokens, 131072);
  assert.deepEqual(model.input, ["text", "image"]);
  assert.deepEqual(getSupportedThinkingLevels(model), ["off", "low", "high", "max"]);
  for (const [level, expected] of [["off", "none"], ["low", "low"], ["high", "high"], ["max", "max"]]) {
    assert.equal((await payload(model, level)).reasoning_effort, expected);
  }
});

test("generic models use advertised data and conservative fallback", async (t) => {
  const h = await setup(t, [
    { id: "known", context_length: 64000, max_output_tokens: 4096, architecture: { input_modalities: ["text", "image"] }, reasoning: true, reasoning_efforts: ["none", "low", "high"] },
    { id: "unknown" },
  ], { profile: "" });
  const [known, unknown] = h.registrations[0].models;
  assert.equal(known.contextWindow, 64000);
  assert.equal(known.maxTokens, 4096);
  assert.deepEqual(known.input, ["text", "image"]);
  assert.equal((await payload(known, "off")).reasoning_effort, "none");
  assert.equal(unknown.contextWindow, 8192);
  assert.equal(unknown.maxTokens, 8192);
  assert.equal(unknown.reasoning, false);
});

test("generic output limits respect the context window", async (t) => {
  const h = await setup(t, [
    { id: "large", context_length: 262144 },
    { id: "small-output", context_length: 262144, max_output_tokens: 4096 },
    { id: "large-output", context_length: 262144, max_output_tokens: 65536 },
    { id: "capped", context_length: 6144, max_output_tokens: 65536 },
  ], { profile: "" });
  assert.deepEqual(h.registrations[0].models.map((model) => model.maxTokens), [32768, 4096, 65536, 6144]);
});

test("advertised output overrides the catalog limit", async (t) => {
  const h = await setup(t, [{ id: "glm-5.3-flash", max_output_tokens: 4096 }], { argv: ["--full-model-catalog"] });
  assert.equal(h.registrations[0].models[0].maxTokens, 4096);
});

test("refresh updates models and keeps the last catalog after failure", async (t) => {
  const h = await setup(t, [{ id: "one" }], { profile: "" });
  h.setResult([{ id: "two" }], 200);
  await h.emit("/model");
  assert.equal(h.registrations.at(-1).models[0].id, "two");
  h.setResult([], 503);
  await h.emit("/model");
  assert.equal(h.registrations.length, 2);
});

test("llama.cpp discovery uses the active slot context", async (t) => {
  const h = await setup(t, [{ id: "local", meta: { n_ctx: 6144, n_ctx_train: 8192 } }], { profile: "" });
  assert.equal(h.registrations[0].models[0].contextWindow, 6144);
  assert.equal(h.registrations[0].models[0].maxTokens, 6144);
  assert.equal(console.warn.mock.callCount(), 0);
  h.setResult([{ id: "local", meta: { n_ctx: 32768 } }]);
  await h.emit("/model");
  assert.equal(h.registrations[1].models[0].contextWindow, 32768);
  assert.equal(h.registrations[1].models[0].maxTokens, 32768);
});
