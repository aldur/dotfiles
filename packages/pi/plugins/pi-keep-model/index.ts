import type { ThinkingLevel } from "@earendil-works/pi-agent-core";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

// Pi reuses the module when it creates the next extension instance.
let selection: { provider: string; id: string; thinkingLevel: ThinkingLevel } | undefined;

export default function (pi: ExtensionAPI) {
  pi.on("session_shutdown", (event, ctx) => {
    if (ctx.mode !== "tui" || event.reason !== "new" || !ctx.model) return;
    selection = { provider: ctx.model.provider, id: ctx.model.id, thinkingLevel: pi.getThinkingLevel() };
  });

  pi.on("session_start", async (event, ctx) => {
    const previous = selection;
    selection = undefined;
    if (ctx.mode !== "tui" || event.reason !== "new" || !previous) return;
    const { provider, id, thinkingLevel } = previous;
    if (ctx.model?.provider !== provider || ctx.model.id !== id) {
      const model = ctx.modelRegistry.find(provider, id);
      if (!model || !(await pi.setModel(model))) {
        ctx.ui.notify(`Cannot restore ${provider}/${id}.`, "warning");
        return;
      }
    }
    pi.setThinkingLevel(thinkingLevel);
  });
}
