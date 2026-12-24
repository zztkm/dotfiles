import { createProvider, lazyStream, type Model, type Provider, type ProviderStreams } from "@earendil-works/pi-ai";
import { openAICompletionsApi, openAIResponsesApi } from "@earendil-works/pi-ai/compat";
import type { ExtensionAPI, ExtensionCommandContext } from "@earendil-works/pi-coding-agent";
import { spawn, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { closeSync, constants, openSync, readFileSync } from "node:fs";
import {
	access,
	appendFile,
	mkdir,
	readdir,
	open as openFile,
	readFile,
	rename,
	rm,
	stat,
	unlink,
	writeFile,
} from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const EXTENSION_DIR = dirname(fileURLToPath(import.meta.url));
const PROVIDER_ID = "ds4";
const MANAGED_BY = "zztkm-ds4-provider";

const SETTINGS_CANDIDATES = [
	join(homedir(), ".pi", "ds4", "settings.json"),
	join(EXTENSION_DIR, "..", "..", "ds4", "settings.json"),
];

type ProviderProtocol = "openai-completions" | "openai-responses";

type ProfileConfig = {
	id: string;
	name: string;
	modelPath: string;
	mtpPath?: string;
	visionPath?: string;
	dspark?: boolean;
	ssdStreaming?: boolean;
	ssdStreamingCacheExperts?: string;
	prefillChunk?: number;
	extraArgs?: string[];
	kvDir?: string;
};

type ResolvedProfile = ProfileConfig & {
	modelPath: string;
	mtpPath?: string;
	visionPath?: string;
	dspark: boolean;
	ssdStreaming: boolean;
	kvDir: string;
};

type LoadedSettings = {
	contextTokens: number;
	maxTokens: number;
	protocol: ProviderProtocol;
	ds4Root: string;
	dataDir: string;
	logMaxMb: number;
	logRotateCount: number;
	host: string;
	port: number;
	serverBinary: string;
	kvDiskSpaceMb: number;
	kvDiskDir: string;
	readyTimeoutMs: number;
	apiKey: string;
	profiles: ResolvedProfile[];
	settingsPath: string;
};

type ServerEndpoint = {
	host: string;
	port: number;
	origin: string;
	apiBaseUrl: string;
};

type ServerState = {
	managedBy: string;
	pid: number;
	processStart?: string;
	host: string;
	port: number;
	origin: string;
	apiBaseUrl: string;
	baseUrl: string;
	cwd: string;
	binary: string;
	args: string[];
	startedAt: number;
	startedAtIso: string;
	profileId: string;
	profileFingerprint: string;
	modelPath: string;
	mtpPath?: string | null;
	visionPath?: string | null;
	kvDir: string;
	dspark: boolean;
	ssdStreaming: boolean;
	contextTokens: number;
	stopping?: boolean;
	stoppingAt?: number;
	stoppingAtIso?: string;
};

type Lease = {
	managedBy: string;
	usesDs4: true;
	pid: number;
	processStart: string;
	cwd: string;
	startedAt: number;
	updatedAt: number;
	updatedAtIso: string;
};

type RuntimePreferences = {
	contextTokens?: number;
};

type StatusCallback = (message: string | undefined) => void;

const HEARTBEAT_MS = 10_000;
const LEASE_TTL_MS = 45_000;
const LOCK_STALE_MS = 60_000;
const LOCK_TIMEOUT_MS = 30_000;
const STARTUP_LOCK_TIMEOUT_MS = 24 * 60 * 60_000;
const HTTP_CHECK_TIMEOUT_MS = 1_500;
const SHUTDOWN_GRACE_MS = 60_000;
const WATCHDOG_POLL_MS = 2_000;
const LOG_TAIL_BYTES = 256 * 1024;
const LOG_MAX_LINES = 2_000;

// --- utilities ---

const sleep = (ms: number) => new Promise((resolvePromise) => setTimeout(resolvePromise, ms));

function describeError(error: unknown): string {
	return error instanceof Error ? error.message : String(error);
}

function expandPath(value: string): string {
	if (value === "~") return homedir();
	if (value.startsWith("~/")) return join(homedir(), value.slice(2));
	if (value.startsWith("~")) return join(homedir(), value.slice(1));
	return resolve(value);
}

function shellQuote(value: string): string {
	return /^[A-Za-z0-9_./:=+-]+$/.test(value) ? value : `'${value.replace(/'/g, `'\\''`)}'`;
}

const ESC = String.fromCharCode(0x1b);
const BEL = String.fromCharCode(0x07);
const ANSI_RE = new RegExp(
	`${ESC}(?:\\[[0-?]*[ -/]*[@-~]|\\][^${BEL}]*(?:${BEL}|${ESC}\\\\)|_[^${BEL}]*(?:${BEL}|${ESC}\\\\))`,
	"g",
);
function stripAnsi(value: string): string {
	return value.replace(ANSI_RE, "");
}

// --- settings ---

function settingsKeyForEnv(envName: string): string {
	return envName
		.replace(/^DS4_/, "")
		.toLowerCase()
		.replace(/_([a-z])/g, (_m, c: string) => c.toUpperCase());
}

function readRawSettings(): { path: string; data: Record<string, unknown> } {
	const envPath = process.env.DS4_SETTINGS_FILE;
	const candidates = envPath ? [expandPath(envPath), ...SETTINGS_CANDIDATES] : SETTINGS_CANDIDATES;
	let lastError: Error | undefined;
	for (const path of candidates) {
		try {
			const parsed = JSON.parse(readFileSync(path, "utf8"));
			if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
				throw new Error("settings root must be a JSON object");
			}
			return { path, data: parsed as Record<string, unknown> };
		} catch (error: any) {
			if (error?.code === "ENOENT") continue;
			lastError = error instanceof Error ? error : new Error(String(error));
		}
	}
	if (lastError) throw new Error(`Failed to read ds4 settings: ${lastError.message}`);
	return { path: candidates[0]!, data: {} };
}

const RAW_SETTINGS = readRawSettings();

function settingValue(envName: string): unknown {
	if (process.env[envName] !== undefined) return process.env[envName];
	const snake = envName.replace(/^DS4_/, "").toLowerCase();
	for (const key of [envName, settingsKeyForEnv(envName), envName.toLowerCase(), snake]) {
		if (Object.prototype.hasOwnProperty.call(RAW_SETTINGS.data, key)) return RAW_SETTINGS.data[key];
	}
	return undefined;
}

function configString(envName: string, defaultValue?: string): string | undefined {
	const value = settingValue(envName);
	if (value === undefined || value === null) return defaultValue;
	if (typeof value === "string") return value;
	if (typeof value === "number" || typeof value === "boolean") return String(value);
	throw new Error(`${envName} must be a string`);
}

function configNumber(envName: string, defaultValue: number): number {
	const value = settingValue(envName);
	if (value === undefined || value === null || value === "") return defaultValue;
	const number = typeof value === "number" ? value : typeof value === "string" ? Number(value) : NaN;
	if (!Number.isFinite(number)) throw new Error(`${envName} must be a finite number`);
	return number;
}

function selectedProtocol(): ProviderProtocol {
	const raw = configString("DS4_PROTOCOL", "openai-responses")?.toLowerCase();
	switch (raw) {
		case "openai":
		case "openai-completions":
		case "chat":
		case "chat-completions":
			return "openai-completions";
		case "responses":
		case "openai-responses":
			return "openai-responses";
		default:
			throw new Error(`Invalid DS4_PROTOCOL=${raw}; expected openai or openai-responses`);
	}
}

function parseProfiles(raw: unknown): ProfileConfig[] {
	if (raw === undefined) return [];
	if (!Array.isArray(raw)) throw new Error("profiles must be an array");
	return raw.map((entry, index) => {
		if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
			throw new Error(`profiles[${index}] must be an object`);
		}
		const profile = entry as Record<string, unknown>;
		const id = profile.id;
		const name = profile.name;
		const modelPath = profile.modelPath ?? profile.model_path;
		if (typeof id !== "string" || !id.trim()) throw new Error(`profiles[${index}].id must be a non-empty string`);
		if (typeof name !== "string" || !name.trim()) throw new Error(`profiles[${index}].name must be a non-empty string`);
		if (typeof modelPath !== "string" || !modelPath.trim()) {
			throw new Error(`profiles[${index}].modelPath must be a non-empty string`);
		}
		const mtpPath = profile.mtpPath ?? profile.mtp_path;
		const visionPath = profile.visionPath ?? profile.vision_path ?? profile.vision;
		const prefillChunk = profile.prefillChunk ?? profile.prefill_chunk;
		const extraArgs = profile.extraArgs ?? profile.extra_args;
		const cacheExperts = profile.ssdStreamingCacheExperts ?? profile.ssd_streaming_cache_experts;
		const kvDir = profile.kvDir ?? profile.kv_dir;
		return {
			id: id.trim(),
			name: name.trim(),
			modelPath: String(modelPath),
			mtpPath: typeof mtpPath === "string" && mtpPath.trim() ? mtpPath : undefined,
			visionPath: typeof visionPath === "string" && visionPath.trim() ? visionPath : undefined,
			dspark: Boolean(profile.dspark),
			ssdStreaming: Boolean(profile.ssdStreaming ?? profile.ssd_streaming),
			ssdStreamingCacheExperts: typeof cacheExperts === "string" && cacheExperts.trim() ? cacheExperts : undefined,
			prefillChunk:
				typeof prefillChunk === "number" && Number.isInteger(prefillChunk) && prefillChunk > 0
					? prefillChunk
					: undefined,
			extraArgs: Array.isArray(extraArgs) ? extraArgs.map(String) : undefined,
			kvDir: typeof kvDir === "string" && kvDir.trim() ? kvDir : undefined,
		};
	});
}

function defaultProfiles(): ProfileConfig[] {
	return [
		{
			id: "flash",
			name: "DeepSeek V4 Flash · Q2/Q4 imatrix",
			modelPath:
				"~/dev/github.com/antirez/ds4/gguf/DeepSeek-V4-Flash-Layers37-42Q4KExperts-OtherExpertLayersIQ2XXSGateUp-Q2KDown-AProjQ8-SExpQ8-OutQ8-chat-v2-imatrix-fixed-0731.gguf",
		},
		{
			id: "flash-mxfp4",
			name: "DeepSeek V4 Flash · MXFP4",
			modelPath:
				"~/dev/github.com/antirez/ds4/gguf/DeepSeek-V4-Flash-MXFP4Experts-F16HC-F16Compressor-F16Indexer-Q8Attn-Q8Shared-Q8Out-chat-v2-mxfp4-0731.gguf",
		},
		{
			id: "pro",
			name: "DeepSeek V4 Pro · Q2 imatrix",
			modelPath:
				"~/dev/github.com/antirez/ds4/gguf/DeepSeek-V4-Pro-IQ2XXS-w2Q2K-AProjQ8-SExpQ8-OutQ8-Instruct-imatrix.gguf",
		},
		{
			id: "ds41f-q2-1017",
			name: "DeepSeek V4.1 Flash 1017 · Q2 imatrix",
			modelPath: "~/dev/github.com/antirez/ds4/gguf/DeepSeek-V4.1-Flash-1017-IQ2_XXS-Q2_K-imatrix.gguf",
			ssdStreaming: true,
		},
	];
}

function loadSettings(): LoadedSettings {
	const contextTokens = configNumber("DS4_CONTEXT_TOKENS", 262_144);
	if (!Number.isInteger(contextTokens) || contextTokens <= 0) {
		throw new Error("contextTokens / DS4_CONTEXT_TOKENS must be a positive integer");
	}
	const maxTokens = configNumber("DS4_MAX_TOKENS", 32_768);
	if (!Number.isInteger(maxTokens) || maxTokens <= 0) {
		throw new Error("maxTokens / DS4_MAX_TOKENS must be a positive integer");
	}

	const ds4Root = expandPath(configString("DS4_ROOT", "~/dev/github.com/antirez/ds4")!);
	const dataDir = expandPath(configString("DS4_DIR", configString("DS4_DATA_DIR", "~/.ds4")!)!);
	const logMaxMb = configNumber("DS4_LOG_MAX_MB", 50);
	if (!Number.isInteger(logMaxMb) || logMaxMb <= 0) {
		throw new Error("logMaxMb / DS4_LOG_MAX_MB must be a positive integer");
	}
	const logRotateCount = configNumber("DS4_LOG_ROTATE_COUNT", 3);
	if (!Number.isInteger(logRotateCount) || logRotateCount <= 0) {
		throw new Error("logRotateCount / DS4_LOG_ROTATE_COUNT must be a positive integer");
	}
	const host = configString("DS4_HOST", "127.0.0.1")!;
	const port = configNumber("DS4_PORT", 8000);
	if (!Number.isInteger(port) || port <= 0 || port >= 65536) throw new Error("port must be 1..65535");
	const serverBinary = expandPath(configString("DS4_SERVER_BINARY", join(ds4Root, "ds4-server"))!);
	const kvDiskSpaceMb = configNumber("DS4_KV_DISK_SPACE_MB", 8192);
	const kvDiskDir = expandPath(configString("DS4_KV_DISK_DIR", join(dataDir, "kv-disk"))!);
	const readyTimeoutMs = configNumber("DS4_READY_TIMEOUT_MS", 600_000);
	const apiKey = configString("DS4_API_KEY", "dsv4-local")!;
	const protocol = selectedProtocol();

	const configuredProfiles = parseProfiles(RAW_SETTINGS.data.profiles);
	const profilesSource = configuredProfiles.length > 0 ? configuredProfiles : defaultProfiles();
	const profiles = profilesSource.map((profile) => {
		const modelPath = expandPath(profile.modelPath);
		const mtpPath = profile.mtpPath ? expandPath(profile.mtpPath) : undefined;
		const visionPath = profile.visionPath ? expandPath(profile.visionPath) : undefined;
		const dspark = Boolean(profile.dspark);
		if (dspark && !mtpPath) {
			throw new Error(`profile ${profile.id}: dspark=true requires mtpPath`);
		}
		return {
			...profile,
			modelPath,
			mtpPath,
			visionPath,
			dspark,
			ssdStreaming: Boolean(profile.ssdStreaming),
			kvDir: expandPath(profile.kvDir ?? join(dataDir, `kv-${profile.id}`)),
		} satisfies ResolvedProfile;
	});

	const ids = new Set<string>();
	for (const profile of profiles) {
		if (ids.has(profile.id)) throw new Error(`duplicate profile id: ${profile.id}`);
		ids.add(profile.id);
	}

	return {
		contextTokens,
		maxTokens,
		protocol,
		ds4Root,
		dataDir,
		logMaxMb,
		logRotateCount,
		host,
		port,
		serverBinary,
		kvDiskSpaceMb,
		kvDiskDir,
		readyTimeoutMs,
		apiKey,
		profiles,
		settingsPath: RAW_SETTINGS.path,
	};
}

const SETTINGS = loadSettings();
const DS4_DIR = SETTINGS.dataDir;
const CLIENT_DIR = join(DS4_DIR, "clients");
const LOCK_DIR = join(DS4_DIR, "lock");
const STATE_FILE = join(DS4_DIR, "server.json");
const PREFERENCES_FILE = join(dirname(SETTINGS.settingsPath), "preferences.json");
const LOG_FILE = join(DS4_DIR, "log");
const LEASE_FILE = join(CLIENT_DIR, `${process.pid}.json`);
const PROVIDER_API = SETTINGS.protocol;
const SERVER_MAX_TOKENS = SETTINGS.maxTokens;
const READY_TIMEOUT_MS = SETTINGS.readyTimeoutMs;
const ENDPOINT: ServerEndpoint = (() => {
	const host = SETTINGS.host;
	const port = SETTINGS.port;
	const origin = `http://${host.includes(":") && !host.startsWith("[") ? `[${host}]` : host}:${port}`;
	return { host, port, origin, apiBaseUrl: `${origin}/v1` };
})();

const WATCHDOG_SCRIPT_NAME = "ds4-watchdog.sh";
const WATCHDOG_SCRIPT = configString("DS4_WATCHDOG_SCRIPT")
	? expandPath(configString("DS4_WATCHDOG_SCRIPT")!)
	: join(EXTENSION_DIR, WATCHDOG_SCRIPT_NAME);

const CONTEXT_PRESETS = [
	{ label: "128K", tokens: 131_072 },
	{ label: "256K", tokens: 262_144 },
	{ label: "384K", tokens: 393_216 },
	{ label: "512K", tokens: 524_288 },
	{ label: "1M (experimental)", tokens: 1_048_576 },
] as const;

let heartbeat: ReturnType<typeof setInterval> | undefined;
let startupPromise: Promise<void> | undefined;
let startupProfileId: string | undefined;
let ownProcessStart: string | undefined;
let leaseStartedAt = Date.now();
let watchdogStarted = false;
let runtimeDisposed = false;
let shuttingDown = false;
let providerStatusCallback: StatusCallback | undefined;
let writeSeq = 0;
let availableProfiles = new Map<string, ResolvedProfile>();
let serverContextTokens = SETTINGS.contextTokens;
let contextPreferenceActive = false;

// --- filesystem ---

async function readJson<T>(file: string): Promise<T | undefined> {
	try {
		return JSON.parse(await readFile(file, "utf8")) as T;
	} catch {
		return undefined;
	}
}

async function writeJsonAtomic(file: string, data: unknown): Promise<void> {
	await mkdir(dirname(file), { recursive: true });
	const tmp = `${file}.${process.pid}.${Date.now()}.${++writeSeq}.tmp`;
	await writeFile(tmp, `${JSON.stringify(data, null, 2)}\n`, "utf8");
	await rename(tmp, file);
}

async function removeFile(file: string): Promise<void> {
	try {
		await unlink(file);
	} catch (error: any) {
		if (error?.code !== "ENOENT") throw error;
	}
}

async function appendLog(text: string): Promise<void> {
	await mkdir(DS4_DIR, { recursive: true });
	await appendFile(LOG_FILE, text, "utf8");
}

async function ensureDirs(): Promise<void> {
	await mkdir(CLIENT_DIR, { recursive: true });
	await mkdir(SETTINGS.kvDiskDir, { recursive: true });
}

async function pathExists(path: string): Promise<boolean> {
	try {
		const info = await stat(path);
		return info.isFile() && info.size > 0;
	} catch {
		return false;
	}
}

// --- preferences ---

async function readRuntimePreferences(): Promise<RuntimePreferences> {
	try {
		const parsed = JSON.parse(await readFile(PREFERENCES_FILE, "utf8"));
		if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
			throw new Error("root must be a JSON object");
		}
		const preferences = parsed as RuntimePreferences;
		if (
			preferences.contextTokens !== undefined &&
			(!Number.isInteger(preferences.contextTokens) ||
				!CONTEXT_PRESETS.some((preset) => preset.tokens === preferences.contextTokens))
		) {
			throw new Error(`contextTokens must be one of: ${CONTEXT_PRESETS.map((preset) => preset.tokens).join(", ")}`);
		}
		return preferences;
	} catch (error: any) {
		if (error?.code === "ENOENT") return {};
		throw new Error(`Failed to read ${PREFERENCES_FILE}: ${describeError(error)}`);
	}
}

async function loadContextPreference(): Promise<void> {
	const preferences = await readRuntimePreferences();
	contextPreferenceActive = preferences.contextTokens !== undefined;
	serverContextTokens = preferences.contextTokens ?? SETTINGS.contextTokens;
}

async function saveContextPreference(contextTokens: number | undefined): Promise<void> {
	const preferences = await readRuntimePreferences();
	if (contextTokens === undefined) {
		delete preferences.contextTokens;
	} else {
		preferences.contextTokens = contextTokens;
	}
	if (Object.keys(preferences).length === 0) {
		await removeFile(PREFERENCES_FILE);
	} else {
		await writeJsonAtomic(PREFERENCES_FILE, preferences);
	}
	contextPreferenceActive = contextTokens !== undefined;
	serverContextTokens = contextTokens ?? SETTINGS.contextTokens;
}

// --- process ---

function isPidAlive(pid: unknown): pid is number {
	if (typeof pid !== "number" || !Number.isFinite(pid) || pid <= 0) return false;
	try {
		process.kill(pid, 0);
		return true;
	} catch (error: any) {
		return error?.code === "EPERM";
	}
}

async function execCapture(command: string, args: string[], timeoutMs = 2_000): Promise<string | undefined> {
	return new Promise((resolvePromise) => {
		let stdout = "";
		let stderr = "";
		let settled = false;
		let child: ChildProcess;
		const finish = (value: string | undefined) => {
			if (settled) return;
			settled = true;
			clearTimeout(timeout);
			resolvePromise(value);
		};
		const timeout = setTimeout(() => {
			try {
				child?.kill("SIGTERM");
			} catch {}
			finish(undefined);
		}, timeoutMs);
		timeout.unref?.();
		try {
			child = spawn(command, args, { stdio: ["ignore", "pipe", "pipe"] });
		} catch {
			finish(undefined);
			return;
		}
		child.stdout?.setEncoding("utf8");
		child.stderr?.setEncoding("utf8");
		child.stdout?.on("data", (chunk) => (stdout += chunk));
		child.stderr?.on("data", (chunk) => (stderr += chunk));
		child.on("error", () => finish(undefined));
		child.on("close", (code) => finish(code === 0 ? stdout : stdout || stderr || undefined));
	});
}

async function processArgs(pid: number): Promise<string | undefined> {
	return (await execCapture("ps", ["-p", String(pid), "-o", "args="], 2_000))?.trim();
}

async function processStart(pid: number): Promise<string | undefined> {
	return (await execCapture("ps", ["-p", String(pid), "-o", "lstart="], 2_000))?.trim() || undefined;
}

async function getOwnProcessStart(): Promise<string> {
	ownProcessStart ??= (await processStart(process.pid)) ?? "unknown";
	return ownProcessStart;
}

async function looksLikeDs4Server(pid: number): Promise<boolean> {
	const args = await processArgs(pid);
	return !!args && /(^|[/\s])ds4-server(\s|$)/.test(args);
}

async function processStartMatches(pid: number, expected: string | undefined): Promise<boolean> {
	if (!expected || expected === "unknown") return true;
	const currentStart = await processStart(pid);
	return !!currentStart && currentStart === expected;
}

async function findListeningPids(port = ENDPOINT.port): Promise<number[]> {
	const output = await execCapture("lsof", ["-nP", `-tiTCP:${port}`, "-sTCP:LISTEN"], 2_000);
	const pids: number[] = [];
	for (const line of (output ?? "").split(/\r?\n/)) {
		const pid = Number(line.trim());
		if (Number.isInteger(pid) && isPidAlive(pid) && !pids.includes(pid)) pids.push(pid);
	}
	return pids;
}

async function findListeningDs4ServerPid(): Promise<number | undefined> {
	for (const pid of await findListeningPids()) {
		if (await looksLikeDs4Server(pid)) return pid;
	}
	return undefined;
}

// --- profiles ---

async function discoverAvailableProfiles(): Promise<Map<string, ResolvedProfile>> {
	const available = new Map<string, ResolvedProfile>();
	for (const profile of SETTINGS.profiles) {
		if (!(await pathExists(profile.modelPath))) continue;
		if (profile.dspark && profile.mtpPath && !(await pathExists(profile.mtpPath))) continue;
		if (profile.visionPath && !(await pathExists(profile.visionPath))) continue;
		available.set(profile.id, profile);
	}
	return available;
}

function profileForId(profileId: string): ResolvedProfile {
	const profile = availableProfiles.get(profileId) ?? SETTINGS.profiles.find((p) => p.id === profileId);
	if (!profile) throw new Error(`Unknown ds4 profile: ${profileId}`);
	return profile;
}

function profileHasVision(profile: ResolvedProfile): boolean {
	return Boolean(profile.visionPath || profile.extraArgs?.some((arg) => arg === "--vision"));
}

function serverArgsForProfile(profile: ResolvedProfile): string[] {
	const args = [
		"--model",
		profile.modelPath,
		"--host",
		ENDPOINT.host,
		"--port",
		String(ENDPOINT.port),
		"--ctx",
		String(serverContextTokens),
		"--kv-disk-space-mb",
		String(SETTINGS.kvDiskSpaceMb),
		"--kv-disk-dir",
		profile.kvDir,
	];
	if (profile.ssdStreaming) {
		args.push("--ssd-streaming");
		if (profile.ssdStreamingCacheExperts) {
			args.push("--ssd-streaming-cache-experts", profile.ssdStreamingCacheExperts);
		}
	}
	if (profile.visionPath) {
		args.push("--vision", profile.visionPath);
	}
	if (profile.dspark && profile.mtpPath) {
		args.push("--mtp", profile.mtpPath, "--dspark");
	}
	if (profile.prefillChunk) {
		args.push("--prefill-chunk", String(profile.prefillChunk));
	}
	if (profile.extraArgs?.length) args.push(...profile.extraArgs);
	return args;
}

function profileFingerprint(profile: ResolvedProfile, args: string[]): string {
	const data: Record<string, unknown> = {
		id: profile.id,
		modelPath: profile.modelPath,
		mtpPath: profile.mtpPath ?? null,
		dspark: profile.dspark,
		ssdStreaming: profile.ssdStreaming,
		prefillChunk: profile.prefillChunk ?? null,
		extraArgs: profile.extraArgs ?? [],
		contextTokens: serverContextTokens,
		args,
	};
	if (profile.visionPath) data.visionPath = profile.visionPath;
	return createHash("sha256").update(JSON.stringify(data)).digest("hex").slice(0, 16);
}

// --- lock & server state ---

async function isLockDirStale(lockDir: string): Promise<boolean> {
	const owner = await readJson<{ pid?: number; processStart?: string }>(join(lockDir, "owner.json"));
	if (owner?.pid) {
		if (!isPidAlive(owner.pid)) return true;
		if (owner.processStart && owner.processStart !== "unknown") {
			const currentStart = await processStart(owner.pid);
			if (currentStart && currentStart !== owner.processStart) return true;
		}
	}
	try {
		const info = await stat(lockDir);
		return Date.now() - info.mtimeMs > LOCK_STALE_MS;
	} catch {
		return true;
	}
}

async function withLock<T>(fn: () => Promise<T>, timeoutMs = LOCK_TIMEOUT_MS, abortOnDispose = false): Promise<T> {
	await mkdir(DS4_DIR, { recursive: true });
	const started = Date.now();
	while (true) {
		if (abortOnDispose && (runtimeDisposed || shuttingDown)) throw new Error("ds4 startup cancelled");
		try {
			await mkdir(LOCK_DIR);
			await writeJsonAtomic(join(LOCK_DIR, "owner.json"), {
				managedBy: MANAGED_BY,
				pid: process.pid,
				processStart: await getOwnProcessStart(),
				createdAt: Date.now(),
			});
			break;
		} catch (error: any) {
			if (error?.code !== "EEXIST") throw error;
			if (await isLockDirStale(LOCK_DIR)) {
				await rm(LOCK_DIR, { recursive: true, force: true });
				continue;
			}
			if (timeoutMs > 0 && Date.now() - started > timeoutMs) {
				throw new Error(`Timed out waiting for ds4 lifecycle lock at ${LOCK_DIR}`);
			}
			await sleep(100 + Math.floor(Math.random() * 150));
		}
	}
	try {
		return await fn();
	} finally {
		await rm(LOCK_DIR, { recursive: true, force: true });
	}
}

async function readState(): Promise<ServerState | undefined> {
	return readJson<ServerState>(STATE_FILE);
}

async function clearState(): Promise<void> {
	await removeFile(STATE_FILE);
}

async function isServerStateForLiveManaged(state: ServerState | undefined): Promise<boolean> {
	if (!state || state.managedBy !== MANAGED_BY || !isPidAlive(state.pid)) return false;
	if (!(await looksLikeDs4Server(state.pid))) return false;
	return processStartMatches(state.pid, state.processStart);
}

async function checkHttpReady(): Promise<boolean> {
	const controller = new AbortController();
	const timeout = setTimeout(() => controller.abort(), HTTP_CHECK_TIMEOUT_MS);
	try {
		const response = await fetch(`${ENDPOINT.apiBaseUrl}/models`, { signal: controller.signal });
		return response.ok;
	} catch {
		return false;
	} finally {
		clearTimeout(timeout);
	}
}

async function checkHttpReadyForProfile(profileId: string): Promise<boolean> {
	if (!(await checkHttpReady())) return false;
	const state = await readState();
	return !!state && !state.stopping && state.profileId === profileId && (await isServerStateForLiveManaged(state));
}

async function waitForPidExit(pid: number, timeoutMs: number): Promise<boolean> {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		if (!isPidAlive(pid)) return true;
		await sleep(500);
	}
	return !isPidAlive(pid);
}

// --- lease & watchdog ---

async function isLeaseForLiveProcess(lease: Lease | undefined): Promise<boolean> {
	if (!lease || lease.managedBy !== MANAGED_BY || lease.usesDs4 !== true) return false;
	if (!isPidAlive(lease.pid) || !lease.processStart) return false;
	const currentStart = await processStart(lease.pid);
	return currentStart === lease.processStart;
}

async function touchLease(): Promise<void> {
	const now = Date.now();
	const lease: Lease = {
		managedBy: MANAGED_BY,
		usesDs4: true,
		pid: process.pid,
		processStart: await getOwnProcessStart(),
		cwd: process.cwd(),
		startedAt: leaseStartedAt,
		updatedAt: now,
		updatedAtIso: new Date(now).toISOString(),
	};
	await writeJsonAtomic(LEASE_FILE, lease);
}

function startHeartbeat(): void {
	if (heartbeat) clearInterval(heartbeat);
	heartbeat = setInterval(() => {
		void touchLease().catch(() => {});
	}, HEARTBEAT_MS);
	heartbeat.unref?.();
}

function stopHeartbeat(): void {
	if (heartbeat) {
		clearInterval(heartbeat);
		heartbeat = undefined;
	}
}

async function pruneLeases(): Promise<void> {
	await mkdir(CLIENT_DIR, { recursive: true });
	const entries = await readdir(CLIENT_DIR).catch(() => [] as string[]);
	const now = Date.now();
	for (const entry of entries) {
		if (!entry.endsWith(".json")) continue;
		const file = join(CLIENT_DIR, entry);
		const [lease, info] = await Promise.all([readJson<Lease>(file), stat(file).catch(() => undefined)]);
		const staleByAge = !info || now - info.mtimeMs > LEASE_TTL_MS;
		const staleByProcess = !(await isLeaseForLiveProcess(lease));
		if (staleByAge || staleByProcess) await removeFile(file);
	}
}

async function activeOtherLeases(): Promise<Lease[]> {
	await pruneLeases();
	const entries = await readdir(CLIENT_DIR).catch(() => [] as string[]);
	const ownProcessStart = await getOwnProcessStart();
	const leases: Lease[] = [];
	for (const entry of entries) {
		if (!entry.endsWith(".json")) continue;
		const lease = await readJson<Lease>(join(CLIENT_DIR, entry));
		if (!(await isLeaseForLiveProcess(lease))) continue;
		if (lease!.pid === process.pid && lease!.processStart === ownProcessStart) continue;
		leases.push(lease!);
	}
	return leases;
}

async function assertNoOtherActiveLeases(operation: string): Promise<void> {
	const leases = await activeOtherLeases();
	if (leases.length === 0) return;
	const pids = leases.map((lease) => lease.pid).join(", ");
	throw new Error(
		`Cannot ${operation} while ${leases.length} other Pi session${leases.length === 1 ? " is" : "s are"} using ds4-server (pid${leases.length === 1 ? "" : "s"}: ${pids}).`,
	);
}

async function removeOwnLease(): Promise<void> {
	await removeFile(LEASE_FILE);
}

async function hasRunningWatchdog(): Promise<boolean> {
	const output = await execCapture("ps", ["axww", "-o", "pid=,args="], 2_000);
	const invocation = `${WATCHDOG_SCRIPT_NAME} ${DS4_DIR}`;
	for (const line of (output ?? "").split(/\r?\n/)) {
		const match = line.trim().match(/^(\d+)\s+(.*)$/);
		if (!match) continue;
		const pid = Number(match[1]);
		const args = match[2] ?? "";
		if (pid !== process.pid && args.includes(invocation)) return true;
	}
	return false;
}

async function ensureWatchdog(): Promise<void> {
	if (watchdogStarted) return;
	await mkdir(DS4_DIR, { recursive: true });
	try {
		await access(WATCHDOG_SCRIPT, constants.F_OK);
	} catch {
		throw new Error(`Cannot find ${WATCHDOG_SCRIPT_NAME} at ${WATCHDOG_SCRIPT}`);
	}
	if (await hasRunningWatchdog()) {
		watchdogStarted = true;
		return;
	}
	const logFd = openSync(LOG_FILE, "a");
	try {
		const child = spawn("/bin/sh", [WATCHDOG_SCRIPT, DS4_DIR], {
			detached: true,
			stdio: ["ignore", logFd, logFd],
			env: {
				...process.env,
				DS4_DIR,
				DS4_CLIENT_DIR: CLIENT_DIR,
				DS4_STATE_FILE: STATE_FILE,
				DS4_LOG_FILE: LOG_FILE,
				DS4_LOG_MAX_BYTES: String(SETTINGS.logMaxMb * 1024 * 1024),
				DS4_LOG_ROTATE_COUNT: String(SETTINGS.logRotateCount),
				DS4_BASE_URL: ENDPOINT.apiBaseUrl,
				DS4_PORT: String(ENDPOINT.port),
				DS4_LEASE_TTL_S: String(Math.ceil(LEASE_TTL_MS / 1000)),
				DS4_WATCHDOG_POLL_S: String(Math.max(1, Math.ceil(WATCHDOG_POLL_MS / 1000))),
				DS4_SHUTDOWN_GRACE_S: String(Math.ceil(SHUTDOWN_GRACE_MS / 1000)),
			},
		});
		child.unref();
		watchdogStarted = true;
	} finally {
		closeSync(logFd);
	}
}

async function activateLease(): Promise<void> {
	await ensureDirs();
	await touchLease();
	await pruneLeases();
	await ensureWatchdog();
	startHeartbeat();
}

// --- server lifecycle ---

async function stopServerPidLocked(pid: number, reason: string): Promise<void> {
	const previous = await readState();
	if (previous && previous.managedBy !== MANAGED_BY) {
		throw new Error(
			`Refusing to stop ds4-server pid=${pid}: owned by ${previous.managedBy} (this extension manages only ${MANAGED_BY})`,
		);
	}
	const now = Date.now();
	const serverProcessStart = previous?.processStart ?? (await processStart(pid));
	await writeJsonAtomic(STATE_FILE, {
		...(previous ?? {
			managedBy: MANAGED_BY,
			pid,
			host: ENDPOINT.host,
			port: ENDPOINT.port,
			origin: ENDPOINT.origin,
			apiBaseUrl: ENDPOINT.apiBaseUrl,
			baseUrl: ENDPOINT.apiBaseUrl,
			cwd: SETTINGS.ds4Root,
			binary: SETTINGS.serverBinary,
			args: [],
			startedAt: now,
			startedAtIso: new Date(now).toISOString(),
			profileId: "unknown",
			profileFingerprint: "",
			modelPath: "",
			kvDir: SETTINGS.kvDiskDir,
			dspark: false,
			ssdStreaming: false,
			contextTokens: serverContextTokens,
		}),
		pid,
		processStart: serverProcessStart,
		stopping: true,
		stoppingAt: now,
		stoppingAtIso: new Date(now).toISOString(),
	} satisfies ServerState);

	await appendLog(`\n[${new Date().toISOString()}] ${reason}; stopping ds4-server pid=${pid}\n`);
	try {
		process.kill(pid, "SIGTERM");
	} catch (error: any) {
		if (error?.code !== "ESRCH") throw error;
	}
	if (!(await waitForPidExit(pid, SHUTDOWN_GRACE_MS))) {
		await appendLog(`[${new Date().toISOString()}] ds4-server pid=${pid} still alive; sending SIGKILL\n`);
		try {
			process.kill(pid, "SIGKILL");
		} catch {}
		await waitForPidExit(pid, 5_000);
	}
	if (isPidAlive(pid)) throw new Error(`ds4-server pid ${pid} did not exit`);
	await clearState();
	await appendLog(`[${new Date().toISOString()}] ds4-server pid=${pid} stopped\n`);
}

async function waitForServerReady(profileId: string, onStatus?: StatusCallback): Promise<void> {
	const started = Date.now();
	let lastStatus = 0;
	while (Date.now() - started < READY_TIMEOUT_MS) {
		if (runtimeDisposed || shuttingDown) return;
		if (await checkHttpReadyForProfile(profileId)) return;
		const state = await readState();
		if (state?.pid && !(await isServerStateForLiveManaged(state)) && !state.stopping) {
			throw new Error(`ds4-server exited before becoming ready; see ${LOG_FILE}`);
		}
		if (Date.now() - lastStatus > 10_000) {
			onStatus?.(`ds4-server starting (${Math.round((Date.now() - started) / 1000)}s)`);
			lastStatus = Date.now();
		}
		await sleep(1_000);
	}
	throw new Error(`Timed out waiting for ds4-server at ${ENDPOINT.apiBaseUrl}; see ${LOG_FILE}`);
}

async function startServerLocked(profile: ResolvedProfile): Promise<void> {
	try {
		await access(SETTINGS.serverBinary, constants.X_OK);
	} catch {
		throw new Error(`Cannot execute ds4-server at ${SETTINGS.serverBinary}`);
	}
	if (!(await pathExists(profile.modelPath))) {
		throw new Error(`Model not found for profile ${profile.id}: ${profile.modelPath}`);
	}
	if (profile.dspark && profile.mtpPath && !(await pathExists(profile.mtpPath))) {
		throw new Error(`MTP model not found for profile ${profile.id}: ${profile.mtpPath}`);
	}
	if (profile.visionPath && !(await pathExists(profile.visionPath))) {
		throw new Error(`Vision encoder not found for profile ${profile.id}: ${profile.visionPath}`);
	}

	const listeningPid = (await findListeningPids())[0];
	if (listeningPid) {
		const args = await processArgs(listeningPid);
		throw new Error(
			`Cannot start ds4-server: ${ENDPOINT.origin} is already in use by pid ${listeningPid}${args ? ` (${args})` : ""}. Stop the foreign process first; this extension will not take it over.`,
		);
	}

	await mkdir(profile.kvDir, { recursive: true });
	const serverArgs = serverArgsForProfile(profile);
	const fingerprint = profileFingerprint(profile, serverArgs);

	await appendLog(
		`\n[${new Date().toISOString()}] start ds4-server (${profile.id})\n$ ${[SETTINGS.serverBinary, ...serverArgs].map(shellQuote).join(" ")}\n`,
	);
	const logFd = openSync(LOG_FILE, "a");
	let childPid: number | undefined;
	try {
		const child = spawn(SETTINGS.serverBinary, serverArgs, {
			cwd: SETTINGS.ds4Root,
			detached: true,
			stdio: ["ignore", logFd, logFd],
			env: process.env,
		});
		child.unref();
		childPid = child.pid;
	} finally {
		closeSync(logFd);
	}
	if (!childPid) throw new Error("Failed to start ds4-server: no child PID");

	const now = Date.now();
	const serverProcessStart = await processStart(childPid);
	const state: ServerState = {
		managedBy: MANAGED_BY,
		pid: childPid,
		processStart: serverProcessStart,
		host: ENDPOINT.host,
		port: ENDPOINT.port,
		origin: ENDPOINT.origin,
		apiBaseUrl: ENDPOINT.apiBaseUrl,
		baseUrl: ENDPOINT.apiBaseUrl,
		cwd: SETTINGS.ds4Root,
		binary: SETTINGS.serverBinary,
		args: serverArgs,
		startedAt: now,
		startedAtIso: new Date(now).toISOString(),
		profileId: profile.id,
		profileFingerprint: fingerprint,
		modelPath: profile.modelPath,
		mtpPath: profile.mtpPath ?? null,
		visionPath: profile.visionPath ?? null,
		kvDir: profile.kvDir,
		dspark: profile.dspark,
		ssdStreaming: profile.ssdStreaming,
		contextTokens: serverContextTokens,
	};
	await writeJsonAtomic(STATE_FILE, state);
}

function serverMatchesProfile(state: ServerState | undefined, profile: ResolvedProfile): boolean {
	if (!state) return false;
	const args = serverArgsForProfile(profile);
	const fingerprint = profileFingerprint(profile, args);
	return state.profileId === profile.id && state.profileFingerprint === fingerprint;
}

async function ensureServerManagedInner(profileId: string, onStatus?: StatusCallback): Promise<void> {
	if (runtimeDisposed || shuttingDown) return;
	let stoppingPid: number | undefined;
	const profile = profileForId(profileId);
	if (!availableProfiles.has(profileId)) {
		throw new Error(
			`ds4 profile ${profileId} is unavailable (missing model${profile.dspark ? ", MTP" : ""}${
				profile.visionPath ? ", or vision encoder" : ""
			} GGUF); see ${SETTINGS.settingsPath}`,
		);
	}

	await withLock(
		async () => {
			await activateLease();
			if (runtimeDisposed || shuttingDown) return;
			await touchLease();
			await pruneLeases();

			const state = await readState();
			if (await isServerStateForLiveManaged(state)) {
				if (state!.stopping) {
					stoppingPid = state!.pid;
					return;
				}
				if (serverMatchesProfile(state, profile)) return;
				await assertNoOtherActiveLeases(`switch ds4-server from ${state!.profileId} to ${profile.id}`);
				onStatus?.(`switching ds4-server to ${profile.id}`);
				await stopServerPidLocked(state!.pid, `switch ds4-server to ${profile.id}`);
			} else if (state?.pid) {
				await clearState();
			}

			const foreignPid = await findListeningDs4ServerPid();
			if (foreignPid) {
				const foreignState = await readState();
				const owner = foreignState?.managedBy ?? "unknown/unmanaged";
				const args = await processArgs(foreignPid);
				throw new Error(
					`Port ${ENDPOINT.port} is already used by ds4-server pid=${foreignPid} (managedBy=${owner}${args ? `; ${args}` : ""}). Stop it manually before starting a profile from this extension.`,
				);
			}

			onStatus?.(`starting ds4-server (${profile.id})`);
			await startServerLocked(profile);
		},
		STARTUP_LOCK_TIMEOUT_MS,
		true,
	);

	if (runtimeDisposed || shuttingDown) return;
	if (stoppingPid) {
		onStatus?.("waiting for previous ds4-server shutdown");
		if (!(await waitForPidExit(stoppingPid, SHUTDOWN_GRACE_MS))) {
			throw new Error(`Previous ds4-server pid ${stoppingPid} did not exit`);
		}
		await withLock(async () => {
			const state = await readState();
			if (state?.pid === stoppingPid && !isPidAlive(stoppingPid)) await clearState();
		}, LOCK_TIMEOUT_MS);
		return ensureServerManagedInner(profileId, onStatus);
	}
	await waitForServerReady(profileId, onStatus);
}

function ensureServerManaged(profileId: string, onStatus?: StatusCallback): Promise<void> {
	if (startupPromise) {
		if (startupProfileId === profileId) return startupPromise;
		return startupPromise.catch(() => {}).then(() => ensureServerManaged(profileId, onStatus));
	}
	startupProfileId = profileId;
	const promise = ensureServerManagedInner(profileId, onStatus).finally(() => {
		if (startupPromise === promise) {
			startupPromise = undefined;
			startupProfileId = undefined;
		}
	});
	startupPromise = promise;
	return promise;
}

async function stopServerManually(): Promise<boolean> {
	return withLock(async () => {
		const state = await readState();
		if (await isServerStateForLiveManaged(state)) {
			await assertNoOtherActiveLeases("stop ds4-server");
			await stopServerPidLocked(state!.pid, "manual stop from /ds4");
			return true;
		}
		if (state?.pid) await clearState();
		const pid = await findListeningDs4ServerPid();
		if (!pid) return false;
		const foreign = await readState();
		throw new Error(
			`Found foreign ds4-server pid=${pid} (managedBy=${foreign?.managedBy ?? "unknown"}). Stop it outside this extension.`,
		);
	});
}

// --- status & logs ---

async function statusText(): Promise<string> {
	const state = await readState();
	const running = state && !state.stopping && (await isServerStateForLiveManaged(state));
	const lines = [
		`settings: ${SETTINGS.settingsPath}`,
		`preferences: ${PREFERENCES_FILE}`,
		`contextTokens: ${serverContextTokens} (${contextPreferenceActive ? "UI override" : "settings default"})`,
		`maxTokens: ${SERVER_MAX_TOKENS}`,
		`protocol: ${PROVIDER_API}`,
		`endpoint: ${ENDPOINT.apiBaseUrl}`,
		`log: ${LOG_FILE} (${SETTINGS.logMaxMb} MB, ${SETTINGS.logRotateCount} generations)`,
		`available profiles: ${[...availableProfiles.keys()].join(", ") || "(none)"}`,
	];
	if (running && state) {
		lines.push(
			`server: running pid=${state.pid} profile=${state.profileId} fingerprint=${state.profileFingerprint}`,
			`modelPath: ${state.modelPath}`,
			...(state.visionPath ? [`visionPath: ${state.visionPath}`] : []),
			`args: ${state.args.map(shellQuote).join(" ")}`,
		);
	} else {
		const foreign = await findListeningDs4ServerPid();
		lines.push(foreign ? `server: foreign/unmanaged pid=${foreign} on port ${ENDPOINT.port}` : "server: stopped");
	}
	return lines.join("\n");
}

async function readLogTail(): Promise<string[]> {
	try {
		const info = await stat(LOG_FILE);
		if (!info.isFile()) return [`${LOG_FILE} exists but is not a file`];
		const bytes = Math.min(info.size, LOG_TAIL_BYTES);
		const buffer = Buffer.alloc(bytes);
		const file = await openFile(LOG_FILE, "r");
		try {
			await file.read(buffer, 0, bytes, info.size - bytes);
		} finally {
			await file.close();
		}
		let text = stripAnsi(buffer.toString("utf8")).replace(/\r\n/g, "\n").replace(/\r/g, "\n");
		if (info.size > bytes) {
			const firstNewline = text.indexOf("\n");
			if (firstNewline >= 0) text = text.slice(firstNewline + 1);
			text = `[showing last ${bytes} bytes of ${info.size} from ${LOG_FILE}]\n${text}`;
		}
		const lines = text.split("\n");
		if (lines.at(-1) === "") lines.pop();
		return lines.slice(-LOG_MAX_LINES);
	} catch (error: any) {
		if (error?.code === "ENOENT") return [`No ds4 log yet: ${LOG_FILE}`];
		return [`Failed to read ${LOG_FILE}: ${describeError(error)}`];
	}
}

async function showDs4Log(ctx: ExtensionCommandContext): Promise<void> {
	const lines = await readLogTail();
	if (ctx.mode !== "tui") {
		ctx.ui.notify(lines.slice(-40).join("\n"), "info");
		return;
	}
	ctx.ui.notify(lines.slice(-60).join("\n"), "info");
}

// --- context size UI ---

function contextPresetLabel(label: string, tokens: number, current: boolean): string {
	return `${label} — ${tokens.toLocaleString("en-US")} tokens${current ? " (current)" : ""}`;
}

async function selectContextSize(pi: ExtensionAPI, ctx: ExtensionCommandContext): Promise<void> {
	const defaultLabel = `Default — ${SETTINGS.contextTokens.toLocaleString("en-US")} tokens${
		!contextPreferenceActive ? " (current)" : ""
	}`;
	const choices = [
		defaultLabel,
		...CONTEXT_PRESETS.map((preset) =>
			contextPresetLabel(preset.label, preset.tokens, contextPreferenceActive && preset.tokens === serverContextTokens),
		),
	];
	const selected = await ctx.ui.select("Global ds4 context size", choices);
	if (!selected) return;

	const useDefault = selected === defaultLabel;
	const selectedPreset = CONTEXT_PRESETS.find((preset) => selected.startsWith(`${preset.label} — `));
	const nextContextTokens = useDefault ? SETTINGS.contextTokens : selectedPreset?.tokens;
	if (!nextContextTokens) return;
	if (nextContextTokens === serverContextTokens && useDefault === !contextPreferenceActive) {
		ctx.ui.notify(`Context size is already ${serverContextTokens.toLocaleString("en-US")} tokens`, "info");
		return;
	}

	const state = await readState();
	const running = state && !state.stopping && (await isServerStateForLiveManaged(state));
	const warnings: string[] = [];
	if (running && state) {
		warnings.push(`ds4-server profile ${state.profileId} will restart.`);
	}
	if (nextContextTokens < serverContextTokens) {
		warnings.push("The current session may already exceed the smaller context window.");
	}
	if (nextContextTokens === 1_048_576) {
		warnings.push("The 1M preset is experimental and may cause Metal out-of-memory errors.");
	}
	if (warnings.length > 0) {
		const confirmed = await ctx.ui.confirm(
			"Change global ds4 context size?",
			`Changing from ${serverContextTokens.toLocaleString("en-US")} to ${nextContextTokens.toLocaleString(
				"en-US",
			)} tokens. ${warnings.join(" ")}`,
		);
		if (!confirmed) return;
	}

	const activeModelId = ctx.model?.provider === PROVIDER_ID ? ctx.model.id : undefined;
	let restartProfileId: string | undefined;
	await withLock(async () => {
		await assertNoOtherActiveLeases("change the global ds4 context size");
		const lockedState = await readState();
		const lockedRunning = lockedState && !lockedState.stopping && (await isServerStateForLiveManaged(lockedState));

		await saveContextPreference(useDefault ? undefined : nextContextTokens);
		if (lockedRunning && lockedState) {
			restartProfileId = lockedState.profileId;
			await stopServerPidLocked(lockedState.pid, `change ds4 context size to ${nextContextTokens}`);
			await startServerLocked(profileForId(lockedState.profileId));
		}
	});

	registerDs4Provider(pi);
	if (activeModelId) {
		const refreshedModel = ctx.modelRegistry.find(PROVIDER_ID, activeModelId);
		if (refreshedModel && !(await pi.setModel(refreshedModel))) {
			throw new Error(`Could not refresh active model ${PROVIDER_ID}/${activeModelId}`);
		}
	}

	if (restartProfileId) {
		ctx.ui.setStatus("ds4", `restarting ds4-server (${restartProfileId})`);
		try {
			await waitForServerReady(restartProfileId, (message) => ctx.ui.setStatus("ds4", message));
		} finally {
			ctx.ui.setStatus("ds4", undefined);
		}
	}
	ctx.ui.notify(
		`Global ds4 context size set to ${serverContextTokens.toLocaleString("en-US")} tokens${
			contextPreferenceActive ? "" : " (settings default)"
		}`,
		"info",
	);
}

// --- provider ---

function modelCompat(): Model<ProviderProtocol>["compat"] {
	if (PROVIDER_API === "openai-completions") {
		return {
			supportsStore: false,
			supportsDeveloperRole: false,
			supportsReasoningEffort: true,
			supportsUsageInStreaming: true,
			maxTokensField: "max_tokens",
			supportsStrictMode: false,
			thinkingFormat: "deepseek",
			requiresReasoningContentOnAssistantMessages: true,
		};
	}
	return { supportsDeveloperRole: false, supportsStrictMode: false };
}

function ds4Model(profile: ResolvedProfile): Model<ProviderProtocol> {
	const contextWindow = serverContextTokens;
	return {
		id: profile.id,
		name: profile.name,
		api: PROVIDER_API,
		provider: PROVIDER_ID,
		baseUrl: ENDPOINT.apiBaseUrl,
		reasoning: true,
		thinkingLevelMap: {
			off: "none",
			minimal: null,
			low: null,
			medium: null,
			high: "high",
			xhigh: null,
			max: "max",
		},
		input: profileHasVision(profile) ? ["text", "image"] : ["text"],
		contextWindow,
		maxTokens: Math.min(SERVER_MAX_TOKENS, contextWindow),
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
		compat: modelCompat(),
	};
}

function registeredDs4Models(): Model<ProviderProtocol>[] {
	return [...availableProfiles.values()].map(ds4Model);
}

function protocolStreams(): ProviderStreams {
	return PROVIDER_API === "openai-completions" ? openAICompletionsApi() : openAIResponsesApi();
}

function managedStreams(upstream: ProviderStreams): ProviderStreams {
	const prepare = (model: Model<any>, run: () => ReturnType<ProviderStreams["stream"]>) =>
		lazyStream(model, async () => {
			if (!availableProfiles.has(model.id)) {
				throw new Error(`ds4 profile ${model.id} is unavailable; check GGUF paths in ${SETTINGS.settingsPath}`);
			}
			const onStatus = (await checkHttpReadyForProfile(model.id)) ? undefined : providerStatusCallback;
			try {
				onStatus?.("preparing ds4-server");
				await ensureServerManaged(model.id, onStatus);
				return run();
			} finally {
				onStatus?.(undefined);
			}
		});
	return {
		stream: (model, context, options) => prepare(model, () => upstream.stream(model, context, options)),
		streamSimple: (model, context, options) => prepare(model, () => upstream.streamSimple(model, context, options)),
	};
}

function createDs4Provider(): Provider<ProviderProtocol> {
	const provider = createProvider<ProviderProtocol>({
		id: PROVIDER_ID,
		name: "ds4 local",
		baseUrl: ENDPOINT.apiBaseUrl,
		auth: {
			apiKey: {
				name: "Local ds4 server",
				async resolve({ credential }) {
					return {
						auth: { apiKey: credential?.key ?? SETTINGS.apiKey },
						source: "local ds4-server",
					};
				},
			},
		},
		models: registeredDs4Models(),
		api: managedStreams(protocolStreams()),
	});
	return {
		...provider,
		getModels: registeredDs4Models,
		async refreshModels({ signal }) {
			const discovered = await discoverAvailableProfiles();
			if (!signal?.aborted) availableProfiles = discovered;
		},
	};
}

function registerDs4Provider(pi: ExtensionAPI): void {
	pi.registerProvider(createDs4Provider());
}

// --- commands ---

function registerDs4Command(pi: ExtensionAPI): void {
	pi.registerCommand("ds4", {
		description: "Manage local ds4-server profiles and context size",
		handler: async (args, ctx) => {
			if (!ctx.hasUI) return;
			const arg = (args ?? "").trim().toLowerCase();
			const action = arg || (await ctx.ui.select("ds4", ["status", "start", "stop", "context", "log", "reload"]));
			if (!action) return;

			if (action === "status") {
				ctx.ui.notify(await statusText(), "info");
				return;
			}
			if (action === "context") {
				try {
					await selectContextSize(pi, ctx);
				} catch (error) {
					ctx.ui.notify(`Could not change context size: ${describeError(error)}`, "error");
				}
				return;
			}
			if (action === "log") {
				await showDs4Log(ctx);
				return;
			}
			if (action === "reload") {
				availableProfiles = await discoverAvailableProfiles();
				registerDs4Provider(pi);
				ctx.ui.notify(`Reloaded ds4 profiles: ${[...availableProfiles.keys()].join(", ") || "(none)"}`, "info");
				return;
			}
			if (action === "stop") {
				ctx.ui.setStatus("ds4", "stopping ds4-server");
				try {
					const stopped = await stopServerManually();
					ctx.ui.notify(stopped ? "ds4-server stopped" : "ds4-server is not running", "info");
				} catch (error) {
					ctx.ui.notify(`Could not stop ds4-server: ${describeError(error)}`, "error");
				} finally {
					ctx.ui.setStatus("ds4", undefined);
				}
				return;
			}
			if (action === "start") {
				const available = [...availableProfiles.values()];
				if (available.length === 0) {
					ctx.ui.notify(`No available ds4 profiles. Check GGUF paths in ${SETTINGS.settingsPath}`, "warning");
					return;
				}
				const activeId = ctx.model?.provider === PROVIDER_ID ? ctx.model.id : undefined;
				let profileId = activeId && availableProfiles.has(activeId) ? activeId : undefined;
				if (!profileId) {
					const labels = available.map((p) => `${p.id} — ${p.name}`);
					const selected = await ctx.ui.select("Start ds4-server with profile", labels);
					profileId = available.find((p) => `${p.id} — ${p.name}` === selected)?.id;
				}
				if (!profileId) return;
				ctx.ui.setStatus("ds4", `starting ds4-server (${profileId})`);
				try {
					await ensureServerManaged(profileId, (message) => ctx.ui.setStatus("ds4", message));
					registerDs4Provider(pi);
					ctx.ui.notify("ds4-server ready", "info");
				} catch (error) {
					ctx.ui.notify(`Could not start ds4-server: ${describeError(error)}`, "error");
				} finally {
					ctx.ui.setStatus("ds4", undefined);
				}
			}
		},
	});
}

// --- extension entry ---

export default async function (pi: ExtensionAPI) {
	runtimeDisposed = false;
	shuttingDown = false;
	leaseStartedAt = Date.now();
	watchdogStarted = false;
	startupPromise = undefined;
	startupProfileId = undefined;
	providerStatusCallback = undefined;
	await loadContextPreference();
	availableProfiles = await discoverAvailableProfiles();

	registerDs4Provider(pi);
	registerDs4Command(pi);

	pi.on("before_agent_start", (_event, ctx) => {
		providerStatusCallback =
			ctx.model?.provider === PROVIDER_ID ? (message) => ctx.ui.setWorkingMessage(message) : undefined;
	});

	pi.on("agent_settled", (_event, ctx) => {
		if (providerStatusCallback) ctx.ui.setWorkingMessage();
		providerStatusCallback = undefined;
	});

	pi.on("session_shutdown", async (event, ctx) => {
		runtimeDisposed = true;
		providerStatusCallback = undefined;
		stopHeartbeat();
		try {
			if (startupPromise) await Promise.race([startupPromise.catch(() => {}), sleep(5_000)]);
		} catch {}
		if (event.reason !== "quit") return;
		shuttingDown = true;
		try {
			await removeOwnLease();
		} catch (error) {
			ctx.ui.notify(`ds4 lease cleanup failed: ${describeError(error)}`, "error");
		}
	});
}
