/**
 * run-agent context: adds the profile context that run-agent composed to pi's
 * system prompt, and keeps it when the session is resumed.
 *
 * run-agent passes the context file in RUN_AGENT_CONTEXT_FILE instead of
 * `--append-system-prompt <file>`. pi repeats that flag in the resume command it
 * reports to the terminal (OSC 7577), and Rex only trusts a bare
 * `pi --session <id>`, so agents started with the flag never came back after a
 * restart. Without the flag, Rex resumes `pi --session <id>`; the environment
 * variable is gone by then, so the file is also recorded in the session and read
 * back from there.
 *
 * Install: symlink into ~/.pi/agent/extensions/ (scripts/install.sh does this).
 */
import { existsSync, readFileSync } from "node:fs";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const ENV = "RUN_AGENT_CONTEXT_FILE";
const ENTRY = "run-agent-context";
const SECTION = "agent_context";

// The file this pi process was started with. Kept on globalThis because pi loads
// extensions again for each new, resumed or forked session in the same process.
const state = globalThis as { __runAgentContextFile?: string };
if (process.env[ENV]) {
	state.__runAgentContextFile = process.env[ENV];
	// Keep it from leaking into programs pi starts, such as a nested pi.
	delete process.env[ENV];
}

export default function runAgentContext(pi: ExtensionAPI) {
	let file: string | undefined;

	pi.on("session_start", (_event, ctx) => {
		let recorded: string | undefined;
		for (const entry of ctx.sessionManager.getBranch()) {
			if (entry.type === "custom" && entry.customType === ENTRY) {
				recorded = (entry.data as { file?: string } | undefined)?.file;
			}
		}
		// A run-agent launch wins over what the session recorded; a resume
		// without it (the terminal ran `pi --session <id>`) uses the record.
		file = state.__runAgentContextFile ?? recorded;
		if (file && file !== recorded) pi.appendEntry(ENTRY, { file });
	});

	pi.on("before_agent_start", (event) => {
		const sections = event.systemPromptOptions.sections;
		if (file && existsSync(file)) {
			sections[SECTION] = readFileSync(file, "utf8");
		} else {
			delete sections[SECTION];
		}
	});
}
