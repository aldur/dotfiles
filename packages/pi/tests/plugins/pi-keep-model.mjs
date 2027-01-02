import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

const [extensionPath, piRoot] = process.argv.slice(2);
const { loadExtensionsCached } = await import(
  pathToFileURL(join(piRoot, "dist/core/extensions/loader.js"))
);

const agentDir = mkdtempSync(join(tmpdir(), "pi-keep-model-"));
process.env.PI_CODING_AGENT_DIR = agentDir;
process.on("exit", () => rmSync(agentDir, { recursive: true, force: true }));

async function session(model, mode = "tui") {
  const { extensions, errors, runtime } = await loadExtensionsCached([extensionPath], process.cwd());
  assert.deepEqual(errors, []);
  const ctx = {
    mode, model, thinkingLevel: "medium",
    modelRegistry: { find: (provider, id) => ({ provider, id }) },
  };
  const select = (model, source = "set") => extensions[0].handlers.get("model_select")[0]({ model, source }, ctx);
  runtime.setModel = async (next) => {
    ctx.model = next;
    await select(next);
    ctx.thinkingLevel = "low";
    return true;
  };
  runtime.getThinkingLevel = () => ctx.thinkingLevel;
  runtime.setThinkingLevel = (level) => {
    ctx.thinkingLevel = level;
  };
  return {
    ctx,
    select,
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

test("startup restores the last TUI selection for each provider", async () => {
  const first = await session(initial);
  await first.select({ provider: "one", id: "old" });
  await first.select({ provider: "two", id: "second" });
  await first.select({ provider: "one", id: "latest" }, "cycle");
  await first.select({ provider: "one", id: "resumed" }, "restore");
  await (await session(initial, "rpc")).select({ provider: "one", id: "rpc" });
  for (const [provider, id] of [["one", "latest"], ["two", "second"], ["three", "default"]]) {
    const next = await session({ provider, id: "default" });
    await next.emit("session_start", "startup");
    assert.deepEqual(next.ctx.model, { provider, id });
  }
});

test("startup ignores links and unavailable models in shared state", async () => {
  const dir = join(agentDir, ".sandbox-models");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "missing.txt"), "retired");
  symlinkSync("missing.txt", join(dir, "linked.txt"));
  for (const provider of ["linked", "missing"]) {
    const model = { provider, id: "default" };
    const next = await session(model);
    if (provider === "missing") next.ctx.modelRegistry.find = () => undefined;
    const warnings = [];
    next.ctx.ui = { notify: (message) => warnings.push(message) };
    await next.emit("session_start", "startup");
    assert.equal(next.ctx.model, model);
    assert.equal(warnings.length, 1);
  }
});

test("explicit models and existing sessions take precedence", async () => {
  const model = { provider: "explicit", id: "requested" };
  await (await session(model)).select({ ...model, id: "saved" });
  for (const args of [["--model", "requested"], ["--models", "explicit/*"], ["-c"], ["--resume"], ["--session", "id"], ["--fork", "id"]]) {
    process.argv.push(...args);
    try {
      const next = await session(model);
      await next.emit("session_start", "startup");
      assert.equal(next.ctx.model, model);
    } finally {
      process.argv.splice(-args.length);
    }
  }
});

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
  assert.deepEqual(warnings, [["Cannot restore the saved model for local.", "warning"]]);
});
