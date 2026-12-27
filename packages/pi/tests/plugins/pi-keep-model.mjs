import assert from "node:assert/strict";
import { join } from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

const [extensionPath, piRoot] = process.argv.slice(2);
const { loadExtensionsCached } = await import(
  pathToFileURL(join(piRoot, "dist/core/extensions/loader.js"))
);

async function session(model, mode = "tui") {
  const { extensions, errors, runtime } = await loadExtensionsCached([extensionPath], process.cwd());
  assert.deepEqual(errors, []);
  const ctx = {
    mode, model, thinkingLevel: "medium",
    modelRegistry: { find: (provider, id) => ({ provider, id }) },
  };
  runtime.setModel = async (next) => {
    ctx.model = next;
    ctx.thinkingLevel = "low";
    return true;
  };
  runtime.getThinkingLevel = () => ctx.thinkingLevel;
  runtime.setThinkingLevel = (level) => {
    ctx.thinkingLevel = level;
  };
  return {
    ctx,
    emit: (type, reason) => extensions[0].handlers.get(type)[0]({ type, reason }, ctx),
  };
}

const selected = { provider: "local", id: "a" };
const initial = { provider: "remote", id: "a" };

async function newSession(defaultModel, level, mode = "tui") {
  const first = await session(selected, mode);
  first.ctx.thinkingLevel = level;
  await first.emit("session_shutdown", "new");
  return session(defaultModel, mode);
}

test("/new keeps the selected provider and model across extension instances", async () => {
  const next = await newSession(initial, "high");
  await next.emit("session_start", "new");
  assert.deepEqual(next.ctx.model, selected);
  assert.equal(next.ctx.thinkingLevel, "high");
  const resumed = await session(initial);
  await resumed.emit("session_start", "resume");
  assert.equal(resumed.ctx.model, initial);
});

test("/new keeps thinking off when the model stays the same", async () => {
  const next = await newSession(selected, "off");
  await next.emit("session_start", "new");
  assert.equal(next.ctx.thinkingLevel, "off");
});

test("RPC sessions retain Pi's default behavior", async () => {
  const next = await newSession(initial, "high", "rpc");
  await next.emit("session_start", "new");
  assert.equal(next.ctx.model, initial);
  assert.equal(next.ctx.thinkingLevel, "medium");
});

test("/new warns and keeps the default if the previous model is unavailable", async () => {
  const next = await newSession(initial, "high");
  next.ctx.modelRegistry.find = () => undefined;
  const warnings = [];
  next.ctx.ui = { notify: (message, level) => warnings.push([message, level]) };
  await next.emit("session_start", "new");
  assert.equal(next.ctx.model, initial);
  assert.equal(next.ctx.thinkingLevel, "medium");
  assert.deepEqual(warnings, [["Cannot restore local/a.", "warning"]]);
});
