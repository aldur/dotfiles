import assert from "node:assert/strict";

const { default: notify } = await import(process.argv[2]);
const handlers = {};
notify({ on: (name, handler) => { handlers[name] = handler; } });

const output = [];
process.stdout.isTTY = true;
process.stdout.write = (data) => output.push(data);
delete process.env.TMUX;
delete process.env.TMUX_PANE;

for (const mode of ["print", "json", "rpc"]) {
  handlers.session_start({}, { mode });
  handlers.agent_settled({});
  handlers.session_shutdown();
}
assert.deepEqual(output, []);

let input;
const ui = {
  onTerminalInput(handler) {
    input = handler;
    return () => { input = undefined; };
  },
};
handlers.session_start({}, { mode: "tui", ui });
assert.equal(input("a"), undefined);
handlers.agent_settled({});
assert.deepEqual(input("\x1b[O"), { consume: true });
handlers.agent_settled({ aborted: true });
assert.deepEqual(output, ["\x1b[?1004h"]);

handlers.agent_settled({});
process.env.TMUX_PANE = "%1";
handlers.agent_settled({});
input("\x1b[I");
handlers.agent_settled({});
handlers.session_shutdown();
assert.equal(input, undefined);
assert.deepEqual(output, [
  "\x1b[?1004h",
  "\x1b]9;Pi is ready for input\x07",
  "\x07",
  "\x1b[?1004l",
]);
