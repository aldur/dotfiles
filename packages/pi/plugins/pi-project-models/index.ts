import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import {
	getAgentDir, hasTrustRequiringProjectResources, parseArgs, ProjectTrustStore,
	type ExtensionAPI, type ProviderConfig, type ProviderModelConfig,
} from "@earendil-works/pi-coding-agent";

type Model = Partial<Extract<ProviderModelConfig, { type?: "chat" }>> & { id: string };
type Provider = Omit<ProviderConfig, "models" | "oauth"> & {
	models: Model[];
	compat?: Model["compat"];
};

function registerModels(pi: ExtensionAPI, path: string) {
	const { providers }: { providers: Record<string, Provider> } = JSON.parse(readFileSync(path, "utf8"));
	for (const [id, provider] of Object.entries(providers)) {
		if ("modelOverrides" in provider || "oauth" in provider || !provider.models?.length) {
			throw new Error(`${path}: ${id} must define chat models without modelOverrides or oauth`);
		}
		pi.registerProvider(id, {
			...provider,
			models: provider.models.map(model => ({
				name: model.id,
				reasoning: false,
				input: ["text"],
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
				contextWindow: 128000,
				maxTokens: 16384,
				...model,
				compat: { ...provider.compat, ...model.compat },
			})),
		});
	}
}

export default function (pi: ExtensionAPI) {
	const cwd = process.cwd();
	const path = join(cwd, ".pi", "models.json");
	if (!existsSync(path)) return;

	// Register before CLI model selection when trust is already known.
	const approved = parseArgs(process.argv.slice(2)).projectTrustOverride ?? new ProjectTrustStore(getAgentDir()).get(cwd);
	if (approved === false) return;
	if (approved) return registerModels(pi, path);

	// Pi does not include models.json in its project trust check.
	pi.on("session_start", async (_, ctx) => {
		if (ctx.cwd !== cwd || !ctx.isProjectTrusted()) return;
		if (!hasTrustRequiringProjectResources(cwd)) {
			if (!ctx.hasUI || !await ctx.ui.confirm("Load .pi/models.json?", "Providers can run commands and receive credentials.")) return;
		}
		registerModels(pi, path);
	});
}
