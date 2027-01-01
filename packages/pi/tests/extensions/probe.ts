import * as fs from "node:fs";
import subagent from "@subagent@";

export default async function(pi) {
  let agentsTool;
  await subagent({
    ...pi,
    registerTool(definition) {
      if (definition.name === "subagent_agents") agentsTool = definition;
      pi.registerTool(definition);
    },
  });
  pi.on("session_start", () => {
    fs.appendFileSync(process.env.PI_TEST_LOG, JSON.stringify({
      build: "@build@", user: globalThis.piTestUserLoaded === true,
    }) + "\n");
  });
  pi.registerCommand("check-agents", {
    description: "Check discovered subagents",
    async handler(args, ctx) {
      const result = await agentsTool.execute("check", {}, undefined, undefined, ctx);
      // The check polls for this file. Rename it into place so that the check never reads a partial file.
      fs.writeFileSync(`${args}.tmp`, JSON.stringify({ build: "@build@", result }));
      fs.renameSync(`${args}.tmp`, args);
    },
  });
}
