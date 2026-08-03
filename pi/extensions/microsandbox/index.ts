/**
 * Microsandbox bash routing for Pi.
 *
 * Host `pi` stays on the host. bash / `!` run inside a session-scoped
 * microsandbox microVM with the host cwd bind-mounted at /workspace.
 * read / write / edit / grep / find / ls stay on the host (hybrid).
 *
 * Network: left at microsandbox defaults (allowed) so npm/git work.
 * Bash cwd outside the host workspace mount is rejected.
 *
 * Usage:
 *   pi -e ./pi/extensions/microsandbox
 *   pi -e ./pi/extensions/microsandbox --no-msb
 *   /msb status|stop|restart
 *
 * Env:
 *   MSB_IMAGE — OCI image (default: python)
 */

import { createHash } from "node:crypto";
import path from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { type BashOperations, createBashTool } from "@earendil-works/pi-coding-agent";
import { Sandbox } from "microsandbox";

const GUEST_WORKSPACE = "/workspace";
const DEFAULT_IMAGE = "python";
const STATUS_KEY = "msb";

function describeError(error: unknown): string {
	return error instanceof Error ? error.message : String(error);
}

function toPosix(value: string): string {
	return value.split(path.sep).join(path.posix.sep);
}

function isInsideHostPath(root: string, value: string): boolean {
	const relativePath = path.relative(root, value);
	return relativePath === "" || (!relativePath.startsWith("..") && !path.isAbsolute(relativePath));
}

/**
 * Map a host path under localCwd to the guest bind mount.
 * Paths outside the mounted workspace are rejected — the guest has no
 * host bind for them, and we do not fall back to guest-absolute paths
 * that would silently miss the host tree.
 */
function hostPathToGuest(localCwd: string, hostPath: string): string {
	const resolved = path.resolve(hostPath);
	if (!isInsideHostPath(localCwd, resolved)) {
		throw new Error(
			`Bash cwd is outside the mounted workspace (${localCwd}). ` +
				`Only paths under the host cwd (mapped to ${GUEST_WORKSPACE}) are allowed.`,
		);
	}
	const relativePath = path.relative(localCwd, resolved);
	return relativePath ? path.posix.join(GUEST_WORKSPACE, toPosix(relativePath)) : GUEST_WORKSPACE;
}

function toGuestCwd(localCwd: string, cwd: string): string {
	const trimmed = cwd.trim();
	if (!trimmed) return GUEST_WORKSPACE;

	// Already a guest path under the bind mount
	if (trimmed === GUEST_WORKSPACE || trimmed.startsWith(`${GUEST_WORKSPACE}/`)) {
		return path.posix.resolve(trimmed);
	}

	if (path.isAbsolute(trimmed)) {
		return hostPathToGuest(localCwd, trimmed);
	}

	return path.posix.resolve(GUEST_WORKSPACE, toPosix(trimmed));
}

function sanitizeEnv(env: NodeJS.ProcessEnv | undefined): Record<string, string> | undefined {
	if (!env) return undefined;
	const result: Record<string, string> = {};
	for (const [key, value] of Object.entries(env)) {
		if (typeof value === "string") result[key] = value;
	}
	return Object.keys(result).length > 0 ? result : undefined;
}

function sandboxNameForCwd(localCwd: string): string {
	const base = path.basename(localCwd) || "workspace";
	const safeBase = base.replace(/[^a-zA-Z0-9._-]+/g, "-").slice(0, 40);
	const hash = createHash("sha256").update(localCwd).digest("hex").slice(0, 12);
	return `pi-msb-${safeBase}-${hash}`;
}

function createMsbBashOps(sandbox: Sandbox, localCwd: string): BashOperations {
	return {
		exec: async (command, cwd, { onData, signal, timeout, env }) => {
			if (signal?.aborted) throw new Error("aborted");

			const guestCwd = toGuestCwd(localCwd, cwd);
			const envVars = sanitizeEnv(env);

			const handle = await sandbox.execStreamWith("bash", (b) => {
				let builder = b.args(["-lc", command]).cwd(guestCwd);
				if (envVars) builder = builder.envs(envVars);
				// Pi bash timeout is seconds; SDK timeout is milliseconds.
				if (timeout !== undefined && timeout > 0) {
					builder = builder.timeout(timeout * 1000);
				}
				return builder;
			});

			let timedOut = false;
			let exitCode: number | null = null;
			const onAbort = () => {
				void handle.kill().catch(() => {});
			};
			signal?.addEventListener("abort", onAbort, { once: true });

			let timer: ReturnType<typeof setTimeout> | undefined;
			if (timeout !== undefined && timeout > 0) {
				timer = setTimeout(() => {
					timedOut = true;
					void handle.kill().catch(() => {});
				}, timeout * 1000);
			}

			try {
				for await (const event of handle) {
					if (event.kind === "stdout" || event.kind === "stderr") {
						onData(Buffer.from(event.data));
					} else if (event.kind === "exited") {
						exitCode = event.code;
					}
				}
				if (signal?.aborted) throw new Error("aborted");
				if (timedOut) throw new Error(`timeout:${timeout}`);
				return { exitCode };
			} finally {
				if (timer) clearTimeout(timer);
				signal?.removeEventListener("abort", onAbort);
				try {
					await handle[Symbol.asyncDispose]();
				} catch {
					// ignore dispose races after kill
				}
			}
		},
	};
}

export default function (pi: ExtensionAPI) {
	// Prefer session cwd from session_start; process.cwd() is only the pre-session fallback.
	let localCwd = process.cwd();
	let localBash = createBashTool(localCwd);
	const image = process.env.MSB_IMAGE?.trim() || DEFAULT_IMAGE;
	let name = sandboxNameForCwd(localCwd);

	let sandbox: Sandbox | undefined;
	let sandboxStarting: Promise<Sandbox> | undefined;
	let enabled = true;

	pi.registerFlag("no-msb", {
		description: "Disable microsandbox bash routing (use host bash)",
		type: "boolean",
		default: false,
	});

	async function startSandbox(ctx?: ExtensionContext): Promise<Sandbox> {
		ctx?.ui.setStatus(STATUS_KEY, ctx.ui.theme.fg("accent", `msb: starting ${GUEST_WORKSPACE}`));
		// Network intentionally omitted: microsandbox defaults allow egress
		// (npm/git). Do not call .network(NetworkPolicy.none()) here.
		const created = await Sandbox.builder(name)
			.image(image)
			.volume(GUEST_WORKSPACE, (m) => m.bind(localCwd))
			.workdir(GUEST_WORKSPACE)
			.replace()
			.create();
		sandbox = created;
		ctx?.ui.setStatus(STATUS_KEY, ctx.ui.theme.fg("accent", `msb: ${name.slice(0, 28)} (${GUEST_WORKSPACE})`));
		ctx?.ui.notify(
			`microsandbox ready. Host ${localCwd} mounted at ${GUEST_WORKSPACE}; bash/! run in the VM (network allowed).`,
			"info",
		);
		return created;
	}

	async function stopSandbox(ctx?: ExtensionContext): Promise<boolean> {
		const active = sandbox;
		sandbox = undefined;
		sandboxStarting = undefined;
		if (!active) return false;
		ctx?.ui.setStatus(STATUS_KEY, ctx.ui.theme.fg("muted", "msb: stopping"));
		try {
			await active.stop();
			return true;
		} finally {
			ctx?.ui.setStatus(STATUS_KEY, undefined);
		}
	}

	/** Keep host bind root aligned with the session cwd (not process.cwd at load time). */
	async function syncWorkspace(ctx?: ExtensionContext): Promise<void> {
		const nextCwd = ctx?.cwd?.trim() || localCwd;
		if (nextCwd === localCwd) return;
		await stopSandbox(ctx);
		localCwd = nextCwd;
		localBash = createBashTool(localCwd);
		name = sandboxNameForCwd(localCwd);
	}

	async function ensureSandbox(ctx?: ExtensionContext): Promise<Sandbox> {
		if (!enabled) throw new Error("microsandbox disabled (--no-msb)");
		await syncWorkspace(ctx);
		if (sandbox) return sandbox;
		if (!sandboxStarting) {
			sandboxStarting = startSandbox(ctx).finally(() => {
				sandboxStarting = undefined;
			});
		}
		return sandboxStarting;
	}

	pi.registerTool({
		...localBash,
		label: "bash (microsandbox)",
		async execute(id, params, signal, onUpdate, ctx) {
			if (!enabled) {
				await syncWorkspace(ctx);
				return localBash.execute(id, params, signal, onUpdate);
			}
			const active = await ensureSandbox(ctx);
			const tool = createBashTool(localCwd, {
				operations: createMsbBashOps(active, localCwd),
			});
			return tool.execute(id, params, signal, onUpdate);
		},
	});

	pi.on("user_bash", async (_event, ctx) => {
		if (!enabled) return;
		const active = await ensureSandbox(ctx);
		return { operations: createMsbBashOps(active, localCwd) };
	});

	pi.on("session_start", async (_event, ctx) => {
		await syncWorkspace(ctx);
		// Fresh session: never reuse a VM from a previous binding in this process.
		if (sandbox) await stopSandbox(ctx);

		const noMsb = pi.getFlag("no-msb") as boolean;
		if (noMsb) {
			enabled = false;
			ctx.ui.notify("microsandbox disabled via --no-msb", "warning");
			return;
		}
		enabled = true;
		try {
			await ensureSandbox(ctx);
		} catch (error) {
			enabled = false;
			ctx.ui.notify(
				`microsandbox failed to start; falling back to host bash: ${describeError(error)}`,
				"error",
			);
		}
	});

	pi.on("session_shutdown", async (_event, ctx) => {
		await stopSandbox(ctx);
	});

	pi.on("before_agent_start", async (event) => {
		if (!enabled) return;
		const localLine = `Current working directory: ${localCwd}`;
		const guestLine =
			`Current working directory: ${GUEST_WORKSPACE} (microsandbox bash; host files at ${localCwd}; ` +
			`read/write/edit stay on host; bash cwd outside host workspace is rejected)`;
		const systemPrompt = event.systemPrompt.includes(localLine)
			? event.systemPrompt.replace(localLine, guestLine)
			: `${event.systemPrompt}\n\n${guestLine}`;
		return { systemPrompt };
	});

	pi.registerCommand("msb", {
		description: "Manage microsandbox bash isolation (status/stop/restart)",
		handler: async (args, ctx) => {
			if (!ctx.hasUI) return;
			const action =
				(args ?? "").trim().toLowerCase() ||
				(await ctx.ui.select("msb", ["status", "stop", "restart"])) ||
				"";
			if (!action) return;

			if (action === "status") {
				ctx.ui.notify(
					[
						`enabled: ${enabled}`,
						`sandbox: ${sandbox ? name : "(not running)"}`,
						`image: ${image}`,
						`host workspace: ${localCwd}`,
						`guest workspace: ${GUEST_WORKSPACE}`,
						`network: allow (default)`,
						`file tools: host (hybrid)`,
						`bash cwd policy: reject outside host workspace`,
					].join("\n"),
					"info",
				);
				return;
			}
			if (action === "stop") {
				const stopped = await stopSandbox(ctx);
				ctx.ui.notify(stopped ? "microsandbox stopped" : "microsandbox is not running", "info");
				return;
			}
			if (action === "restart") {
				enabled = true;
				await stopSandbox(ctx);
				try {
					await ensureSandbox(ctx);
					ctx.ui.notify("microsandbox restarted", "info");
				} catch (error) {
					enabled = false;
					ctx.ui.notify(`Could not restart: ${describeError(error)}`, "error");
				}
			}
		},
	});
}
