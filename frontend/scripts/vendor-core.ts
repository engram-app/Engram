// Stamp a shared core's header hashes, then copy it into other repos. Used by
// each `*-core-sync.ts` script (i18n core, direct-transfer core): line 1 of
// every stamped file becomes `// <tag> <hash of the rest>`, which the core's
// header test in each repo checks, so a copy edited in place is caught.
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { hash } from "../src/i18n/core/core";

export interface VendoredCore {
	/** The canonical core directory. */
	dir: string;
	/** The header tag, e.g. `i18n-core`. */
	tag: string;
	/** Files whose line 1 carries the header hash. */
	stamped: string[];
	/** Copied as they are, after the stamped files. */
	extra: string[];
}

/** Restamps `core`, then copies it into each `--to <dir>` in `argv`. */
export function syncCore(core: VendoredCore, argv: string[]): void {
	for (const name of core.stamped) {
		const file = join(core.dir, name);
		const text = readFileSync(file, "utf8");
		const body = text.slice(text.indexOf("\n") + 1);
		writeFileSync(file, `// ${core.tag} ${hash(body)}\n${body}`);
	}
	for (const [i, arg] of argv.entries()) {
		if (arg !== "--to") {
			continue;
		}
		const to = argv[i + 1];
		if (!to) {
			throw new Error("--to needs a directory");
		}
		mkdirSync(to, { recursive: true });
		for (const name of [...core.stamped, ...core.extra]) {
			copyFileSync(join(core.dir, name), join(to, name));
		}
		console.log(`${core.tag} -> ${to}`);
	}
}
