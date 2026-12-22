// What a chat box remembers about its link, for when the chat is reopened and
// the host shows the same tool result again. Kept under a hash of the token,
// never the token. A sandbox may block storage: then nothing is remembered.
import { isObject } from "@/lib/is-object";

const PREFIX = "engram:upload-link:";
const KEEP_MS = 30 * 24 * 3600 * 1000;

interface LinkMemory {
	/** Files saved through this link; null when it was not used here. */
	saved: () => number | null;
	/** The link is used, with this many files saved so far. */
	save: (files: number) => void;
}

const NONE: LinkMemory = { saved: () => null, save: () => undefined };

async function keyOf(token: string): Promise<string> {
	const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token));
	return PREFIX + Array.from(new Uint8Array(hash), (b) => b.toString(16).padStart(2, "0")).join("");
}

function read(storage: Storage, key: string): { files: number; at: number } | null {
	try {
		const v: unknown = JSON.parse(storage.getItem(key) ?? "null");
		const files: unknown = isObject(v) ? Reflect.get(v, "files") : null;
		const at: unknown = isObject(v) ? Reflect.get(v, "at") : null;
		return typeof files === "number" && typeof at === "number" ? { files, at } : null;
	} catch {
		return null;
	}
}

function forgetOld(storage: Storage): void {
	for (const key of Object.keys(storage)) {
		if (key.startsWith(PREFIX) && (read(storage, key)?.at ?? 0) < Date.now() - KEEP_MS) {
			storage.removeItem(key);
		}
	}
}

async function linkMemory(token: string): Promise<LinkMemory> {
	try {
		const storage = window.localStorage;
		const key = await keyOf(token);
		return {
			saved: () => read(storage, key)?.files ?? null,
			save(files) {
				try {
					forgetOld(storage);
					storage.setItem(key, JSON.stringify({ files, at: Date.now() }));
				} catch {
					// Full or blocked: the reopened box then shows the drop zone, and
					// the server still refuses the used link.
				}
			},
		};
	} catch {
		return NONE;
	}
}

export type { LinkMemory };
export { linkMemory };
