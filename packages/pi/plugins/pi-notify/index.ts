import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI) {
  let focused = true;
  let unsubscribe: (() => void) | undefined;

  pi.on("session_start", (_event, ctx) => {
    if (ctx.mode !== "tui" || !process.stdout.isTTY) return;
    unsubscribe = ctx.ui.onTerminalInput((data) => {
      if (data !== "\x1b[I" && data !== "\x1b[O") return;
      focused = data === "\x1b[I";
      return { consume: true };
    });
    process.stdout.write("\x1b[?1004h");
  });

  pi.on("agent_settled", (event) => {
    if (!unsubscribe || focused || event.aborted) return;
    // Use the bell in tmux because it can filter OSC 9.
    const tmux = process.env.TMUX || process.env.TMUX_PANE;
    process.stdout.write(tmux ? "\x07" : "\x1b]9;Pi is ready for input\x07");
  });

  pi.on("session_shutdown", () => {
    if (!unsubscribe) return;
    unsubscribe();
    unsubscribe = undefined;
    process.stdout.write("\x1b[?1004l");
  });
}
