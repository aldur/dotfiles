import { spawn } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import type { AgentToolResult, ThinkingLevel } from "@earendil-works/pi-agent-core";
import type { Message } from "@earendil-works/pi-ai";
import {
	SessionManager,
	SettingsManager,
	withFileMutationQueue,
	type ExtensionAPI,
	type ExtensionContext,
} from "@earendil-works/pi-coding-agent";
import type { AgentConfig, AgentScope } from "./agents.ts";

const MAX_CONCURRENCY = positiveInt(process.env.PI_SUBAGENT_CONCURRENCY, 4);
const START_INTERVAL_MS = 1500;
let nextStart = 0;
let startQueue = Promise.resolve();

function waitForWorkerStart(signal?: AbortSignal): Promise<void> {
	const ready = startQueue.then(async () => {
		signal?.throwIfAborted();
		const wait = nextStart - performance.now();
		if (wait > 0) await delay(Math.ceil(wait), undefined, { signal });
		signal?.throwIfAborted();
		nextStart = performance.now() + START_INTERVAL_MS;
	});
	startQueue = ready.catch(() => {});
	return ready;
}

// Workers of one provider share slots, also across parallel tool calls.
const workerPools = new Map<string, { free: number; queue: Array<() => void> }>();

function workerPool(model: string | undefined) {
	const provider = model?.includes("/") ? model.slice(0, model.indexOf("/")) : "";
	let pool = workerPools.get(provider);
	if (!pool) {
		pool = { free: MAX_CONCURRENCY, queue: [] };
		workerPools.set(provider, pool);
	}
	return pool;
}

async function acquireWorkerSlot(model: string | undefined, signal?: AbortSignal): Promise<() => void> {
	signal?.throwIfAborted();
	const pool = workerPool(model);
	const release = () => {
		const next = pool.queue.shift();
		if (next) next();
		else pool.free++;
	};
	if (pool.free > 0) {
		pool.free--;
		return release;
	}
	await new Promise<void>((resolve, reject) => {
		const grant = () => {
			signal?.removeEventListener("abort", abort);
			resolve();
		};
		const abort = () => {
			pool.queue.splice(pool.queue.indexOf(grant), 1);
			reject(signal?.reason);
		};
		pool.queue.push(grant);
		signal?.addEventListener("abort", abort, { once: true });
	});
	return release;
}

export function positiveInt(value: string | undefined, fallback: number): number {
	const number = Number(value);
	return Number.isInteger(number) && number > 0 ? number : fallback;
}

interface UsageStats {
	input: number;
	output: number;
	cacheRead: number;
	cacheWrite: number;
	cost: number;
	contextTokens: number;
	turns: number;
}

export interface SingleResult {
	agent: string;
	agentSource: AgentConfig["source"] | "unknown";
	task: string;
	exitCode: number;
	messages: Message[];
	stderr: string;
	usage: UsageStats;
	model?: string;
	stopReason?: string;
	errorMessage?: string;
	step?: number;
}

export interface SubagentDetails {
	mode: "single" | "parallel" | "chain";
	agentScope: AgentScope;
	projectAgentsDir: string | null;
	results: SingleResult[];
}

export function getFinalOutput(messages: Message[]): string {
	for (let i = messages.length - 1; i >= 0; i--) {
		const msg = messages[i];
		if (msg.role === "assistant") {
			for (const part of msg.content) {
				if (part.type === "text") return part.text;
			}
		}
	}
	return "";
}

export function isFailedResult(result: SingleResult): boolean {
	return result.exitCode !== 0 || result.stopReason === "error" || result.stopReason === "aborted";
}

async function writePromptToTempFile(agentName: string, prompt: string): Promise<{ dir: string; filePath: string }> {
	const tmpDir = await fs.promises.mkdtemp(path.join(os.tmpdir(), "pi-subagent-"));
	const safeName = agentName.replace(/[^\w.-]+/g, "_");
	const filePath = path.join(tmpDir, `prompt-${safeName}.md`);
	await withFileMutationQueue(filePath, async () => {
		await fs.promises.writeFile(filePath, prompt, { encoding: "utf-8", mode: 0o600 });
	});
	return { dir: tmpDir, filePath };
}

function getPiInvocation(args: string[]): { command: string; args: string[] } {
	// Keep the parent wrapper's plugin builds when starting the current script.
	const extensions: unknown = JSON.parse(process.env.DOTFILES_PI_EXTENSIONS ?? "[]");
	if (!Array.isArray(extensions) || extensions.some((path) => typeof path !== "string")) {
		throw new Error("DOTFILES_PI_EXTENSIONS must be a JSON array of paths");
	}
	args = [...args, ...extensions.flatMap((path) => ["-e", path])];

	const currentScript = process.argv[1];
	const isBunVirtualScript = currentScript?.startsWith("/$bunfs/root/");
	if (currentScript && !isBunVirtualScript && fs.existsSync(currentScript)) {
		return { command: process.execPath, args: [currentScript, ...args] };
	}

	const execName = path.basename(process.execPath).toLowerCase();
	const isGenericRuntime = /^(node|bun)(\.exe)?$/.test(execName);
	if (!isGenericRuntime) {
		return { command: process.execPath, args };
	}

	return { command: "pi", args };
}

export type OnUpdateCallback = (partial: AgentToolResult<SubagentDetails>) => void;

export interface DispatchDefaults {
	agentPaths: string[];
	parentSession?: string;
	model?: string;
	thinkingLevel?: ThinkingLevel;
}

export async function runSingleAgent(
	defaultCwd: string,
	dispatchDefaults: DispatchDefaults,
	agents: AgentConfig[],
	agentName: string,
	modelOverride: string | undefined,
	task: string,
	cwd: string | undefined,
	step: number | undefined,
	signal: AbortSignal | undefined,
	onUpdate: OnUpdateCallback | undefined,
	makeDetails: (results: SingleResult[]) => SubagentDetails,
): Promise<SingleResult> {
	signal?.throwIfAborted();
	const agent = agents.find((a) => a.name === agentName);

	if (!agent) {
		const available = agents.map((a) => `"${a.name}"`).join(", ") || "none";
		return {
			agent: agentName,
			agentSource: "unknown",
			task,
			exitCode: 1,
			messages: [],
			stderr: `Unknown agent: "${agentName}". Available agents: ${available}.`,
			usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0, contextTokens: 0, turns: 0 },
			step,
		};
	}

	const sessionCwd = path.resolve(cwd ?? defaultCwd);
	const sessionDir = process.env.PI_CODING_AGENT_SESSION_DIR || SettingsManager.create(sessionCwd).getSessionDir();
	const session = SessionManager.create(sessionCwd, sessionDir, { parentSession: dispatchDefaults.parentSession });
	const sessionFile = session.getSessionFile()!;
	fs.mkdirSync(path.dirname(sessionFile), { recursive: true, mode: 0o700 });
	// Write the empty header so the child can open it without copying parent messages.
	fs.writeFileSync(sessionFile, `${JSON.stringify(session.getHeader())}\n`, { flag: "wx", mode: 0o600 });
	const args: string[] = ["--mode", "json", "-p", "--session", sessionFile, "--name", `subagent:${agentName}`];
	args.push(...dispatchDefaults.agentPaths.flatMap((filePath) => ["--agent", filePath]));
	const inheritsDispatchConfig = !modelOverride && !agent.model;
	const model = modelOverride ?? agent.model ?? dispatchDefaults.model;
	if (model) args.push("--model", model);
	if (inheritsDispatchConfig && dispatchDefaults.thinkingLevel) {
		args.push("--thinking", dispatchDefaults.thinkingLevel);
	}
	if (agent.tools && agent.tools.length > 0) args.push("--tools", agent.tools.join(","));

	let tmpPromptDir: string | null = null;
	let tmpPromptPath: string | null = null;
	let releaseWorkerSlot: (() => void) | undefined;

	const currentResult: SingleResult = {
		agent: agentName,
		agentSource: agent.source,
		task,
		exitCode: 0,
		messages: [],
		stderr: "",
		usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0, contextTokens: 0, turns: 0 },
		model,
		step,
	};

	const emitUpdate = () => {
		if (onUpdate) {
			onUpdate({
				content: [{ type: "text", text: getFinalOutput(currentResult.messages) || "(running...)" }],
				details: makeDetails([currentResult]),
			});
		}
	};

	try {
		if (agent.systemPrompt.trim()) {
			const tmp = await writePromptToTempFile(agent.name, agent.systemPrompt);
			tmpPromptDir = tmp.dir;
			tmpPromptPath = tmp.filePath;
			args.push("--append-system-prompt", tmpPromptPath);
		}

		args.push(`Task: ${task}`);
		let wasAborted = false;
		releaseWorkerSlot = await acquireWorkerSlot(model, signal);
		await waitForWorkerStart(signal);

		const exitCode = await new Promise<number>((resolve) => {
			const invocation = getPiInvocation(args);
			const proc = spawn(invocation.command, invocation.args, {
				cwd: cwd ?? defaultCwd,
				env: { ...process.env, PI_SUBAGENT_WORKER: "1" },
				shell: false,
				stdio: ["ignore", "pipe", "pipe"],
			});
			let buffer = "";

			const processLine = (line: string) => {
				if (!line.trim()) return;
				let event: any;
				try {
					event = JSON.parse(line);
				} catch {
					return;
				}

				if (event.type === "message_end" && event.message) {
					const msg = event.message as Message;
					currentResult.messages.push(msg);

					if (msg.role === "assistant") {
						currentResult.usage.turns++;
						const usage = msg.usage;
						if (usage) {
							currentResult.usage.input += usage.input || 0;
							currentResult.usage.output += usage.output || 0;
							currentResult.usage.cacheRead += usage.cacheRead || 0;
							currentResult.usage.cacheWrite += usage.cacheWrite || 0;
							currentResult.usage.cost += usage.cost?.total || 0;
							currentResult.usage.contextTokens = usage.totalTokens || 0;
						}
						if (!currentResult.model && msg.model) currentResult.model = msg.model;
						if (msg.stopReason) currentResult.stopReason = msg.stopReason;
						currentResult.errorMessage = msg.errorMessage;
					}
					emitUpdate();
				}

				if (event.type === "tool_result_end" && event.message) {
					currentResult.messages.push(event.message as Message);
					emitUpdate();
				}
			};

			proc.stdout.on("data", (data) => {
				buffer += data.toString();
				const lines = buffer.split("\n");
				buffer = lines.pop() || "";
				for (const line of lines) processLine(line);
			});

			proc.stderr.on("data", (data) => {
				currentResult.stderr += data.toString();
			});

			proc.on("close", (code) => {
				if (buffer.trim()) processLine(buffer);
				resolve(code ?? 0);
			});

			proc.on("error", () => {
				resolve(1);
			});

			if (signal) {
				const killProc = () => {
					wasAborted = true;
					proc.kill("SIGTERM");
					setTimeout(() => {
						if (!proc.killed) proc.kill("SIGKILL");
					}, 5000);
				};
				if (signal.aborted) killProc();
				else signal.addEventListener("abort", killProc, { once: true });
			}
		});

		currentResult.exitCode = exitCode;
		if (wasAborted) throw new Error("Subagent was aborted");
		return currentResult;
	} finally {
		releaseWorkerSlot?.();
		if (tmpPromptPath)
			try {
				fs.unlinkSync(tmpPromptPath);
			} catch {
				/* ignore */
			}
		if (tmpPromptDir)
			try {
				fs.rmdirSync(tmpPromptDir);
			} catch {
				/* ignore */
			}
	}
}

export function registerWorkerHooks(pi: ExtensionAPI) {
	let retryDelay = 0;
	const syncEnvironment = (ctx: ExtensionContext) => {
		if (ctx.model) process.env.PI_MODEL = `${ctx.model.provider}/${ctx.model.id}`;
		else delete process.env.PI_MODEL;
		process.env.PI_THINKING = ctx.thinkingLevel ?? pi.getThinkingLevel();
		process.env.PI_SESSION = ctx.sessionManager.getSessionId();
	};
	pi.on("session_start", (_event, ctx) => {
		retryDelay = 0;
		syncEnvironment(ctx);
	});
	pi.on("model_select", (_event, ctx) => syncEnvironment(ctx));
	pi.on("thinking_level_select", (_event, ctx) => syncEnvironment(ctx));
	pi.on("message_end", ({ message }) => {
		if (message.role !== "assistant") return;
		const rateLimited = message.stopReason === "error" &&
			/\b429\b|rate[ _-]?limit|too many requests/i.test(message.errorMessage ?? "");
		retryDelay = rateLimited ? Math.min(retryDelay ? retryDelay * 2 : 10_000, 60_000) : 0;
	});
	pi.on("before_provider_request", async (_event, ctx) => {
		// Keep Pi's retry count and session. Delay only the next request.
		if (retryDelay) await delay(retryDelay, undefined, { signal: ctx.signal });
	});
}
