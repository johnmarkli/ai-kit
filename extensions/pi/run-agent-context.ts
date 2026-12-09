/**
 * Adds the profile context run-agent composed to pi's system prompt, and keeps it
 * when the session is resumed without run-agent (e.g. Rex runs `pi --session <id>`).
 * See README.md, "What run-agent.sh does", for why it isn't passed as a flag.
 *
 * run-agent passes a context ID in RUN_AGENT_CONTEXT_ID; the text lives in
 * ~/.local/state/run-agent/context-<id>.md. Only the ID is recorded in the session,
 * so a session file can't point this extension at another file. The directory is
 * fixed, not $XDG_STATE_HOME, so a restarted terminal finds it whatever its env.
 */
import { closeSync, constants, fstatSync, openSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join } from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const ENV = "RUN_AGENT_CONTEXT_ID";
const ENTRY = "run-agent-context";
const SECTION = "agent_context";
const ID = /^[0-9a-f]{16}$/;

const cacheDir = () => join(homedir(), ".local", "state", "run-agent");

// Which context each session gets: a run-agent launch's ID for the session it
// starts; otherwise the session's own record; otherwise, for /new and forks only,
// the context this process last used. A session's record is only written when it
// has none or a launch changed it, so /resume never adds or rewrites another
// session's profile. Kept on globalThis because pi loads extensions
// again for each session in the same process.
const state = globalThis as { __runAgentLaunchId?: string; __runAgentContextId?: string };
const launched = process.env[ENV];
if (launched && ID.test(launched)) state.__runAgentLaunchId = launched;
// Keep it from leaking into programs pi starts, such as a nested pi.
delete process.env[ENV];

// The ID a session entry names. Older entries stored the file's path; those count
// only if the path is a context file in the state directory.
function recordedId(data: unknown): string | undefined {
	const { id, file } = (data ?? {}) as { id?: unknown; file?: unknown };
	if (typeof id === "string") return ID.test(id) ? id : undefined;
	if (typeof file === "string" && dirname(file) === cacheDir()) {
		return /^context-([0-9a-f]{16})\.md$/.exec(basename(file))?.[1];
	}
	return undefined;
}

// The context text, or undefined unless it's a regular file owned by this user.
// O_NOFOLLOW refuses a symlink in place of the file.
function readContext(id: string): string | undefined {
	let fd: number | undefined;
	try {
		fd = openSync(join(cacheDir(), `context-${id}.md`), constants.O_RDONLY | constants.O_NOFOLLOW);
		const st = fstatSync(fd);
		if (!st.isFile() || (process.getuid && st.uid !== process.getuid())) return undefined;
		return readFileSync(fd, "utf8");
	} catch {
		return undefined;
	} finally {
		if (fd !== undefined) closeSync(fd);
	}
}

export default function runAgentContext(pi: ExtensionAPI) {
	pi.on("session_start", (event, ctx) => {
		let recorded: string | undefined;
		let rejected = false;
		for (const entry of ctx.sessionManager.getBranch()) {
			if (entry.type === "custom" && entry.customType === ENTRY) {
				recorded = recordedId(entry.data);
				rejected = recorded === undefined;
			}
		}
		if (rejected) ctx.ui?.notify?.("run-agent-context: ignored a session entry that isn't a run-agent context ID", "warning");
		const inherits = event.reason === "new" || event.reason === "fork";
		const id = state.__runAgentLaunchId ?? recorded ?? (inherits ? state.__runAgentContextId : undefined);
		state.__runAgentLaunchId = undefined;
		state.__runAgentContextId = id;
		if (!id) return;
		if (readContext(id) === undefined) {
			ctx.ui?.notify?.(`run-agent-context: context ${id} is missing or not a private file; not applied`, "warning");
		}
		if (id !== recorded) pi.appendEntry(ENTRY, { id });
	});

	pi.on("before_agent_start", (event) => {
		const id = state.__runAgentContextId;
		const text = id ? readContext(id) : undefined;
		const sections = event.systemPromptOptions.sections;
		if (text !== undefined) sections[SECTION] = text;
		else delete sections[SECTION];
	});
}
