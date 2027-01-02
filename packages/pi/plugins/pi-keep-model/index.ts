import { randomUUID } from "node:crypto";
import { closeSync, constants, fstatSync, mkdirSync, openSync, readSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { ThinkingLevel } from "@earendil-works/pi-agent-core";
import { getAgentDir, parseArgs, type ExtensionAPI } from "@earendil-works/pi-coding-agent";

type Selection = { provider: string; id: string; thinkingLevel?: ThinkingLevel };

function modelPath(provider: string) {
  return join(getAgentDir(), ".sandbox-models", `${encodeURIComponent(provider)}.txt`);
}

function readModel(provider: string) {
  // Another workspace can replace this file. Do not follow links or block on pipes.
  const fd = openSync(modelPath(provider), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile() || !stat.size || stat.size > 4096) return;
    const data = Buffer.alloc(stat.size);
    if (readSync(fd, data) === stat.size) return data.toString();
  } finally {
    closeSync(fd);
  }
}

// Pi reuses the module when it creates the next extension instance.
let selection: Selection | undefined;

export default function (pi: ExtensionAPI) {
  let restoring = false;

  pi.on("model_select", ({ model, source }, ctx) => {
    if (ctx.mode !== "tui" || source === "restore" || restoring) return;
    const path = modelPath(model.provider);
    const temp = `${path}.${randomUUID()}`;
    try {
      mkdirSync(dirname(path), { recursive: true });
      writeFileSync(temp, model.id, { flag: "wx", mode: 0o600 });
      renameSync(temp, path);
    } catch (error) {
      ctx.ui.notify(`Cannot save model: ${error}`, "warning");
    }
  });

  pi.on("session_shutdown", (event, ctx) => {
    if (ctx.mode !== "tui" || event.reason !== "new" || !ctx.model) return;
    selection = { provider: ctx.model.provider, id: ctx.model.id, thinkingLevel: pi.getThinkingLevel() };
  });

  pi.on("session_start", async (event, ctx) => {
    const previous = selection;
    selection = undefined;
    if (ctx.mode !== "tui") return;
    let target = event.reason === "new" ? previous : undefined;
    if (event.reason === "startup" && ctx.model) {
      const args = parseArgs(process.argv.slice(2));
      if (args.model || args.models || args.continue || args.resume || args.session || args.sessionId || args.fork) return;
      const { provider } = ctx.model;
      try {
        const id = readModel(provider);
        if (!id) return;
        target = { provider, id, thinkingLevel: args.thinking };
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ENOENT") ctx.ui.notify(`Cannot read model: ${error}`, "warning");
        return;
      }
    }
    if (!target) return;
    const { provider, id, thinkingLevel } = target;
    if (ctx.model?.provider !== provider || ctx.model.id !== id) {
      const model = ctx.modelRegistry.find(provider, id);
      restoring = true;
      try {
        if (!model || !(await pi.setModel(model))) {
          ctx.ui.notify(`Cannot restore the saved model for ${provider}.`, "warning");
          return;
        }
      } finally {
        restoring = false;
      }
    }
    if (thinkingLevel) pi.setThinkingLevel(thinkingLevel);
  });
}
