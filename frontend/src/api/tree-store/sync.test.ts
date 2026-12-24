import "fake-indexeddb/auto";
import { beforeEach, describe, expect, it } from "vitest";
import { IdbTreeStore } from "./idb";
import { MemoryTreeStore } from "./memory";
import { toVaultTree } from "./rows";
import { REWALK_MS, syncTree, type TreeApi, type TreePage, type TreeStore } from "./sync";

interface Row {
	id: string;
	name: string;
	parent_id: string | null;
	seq: number;
	dead: boolean;
}

/** The server's rules on plain rows: a walk by id past nothing newer than the
 *  first page's head, then changes by seq, tombstones included. */
class Server implements TreeApi {
	rows = new Map<string, Row>();
	head = 0;
	calls: string[] = [];
	limit = 3;
	/** Runs before each reply: writes that land mid-read. */
	between: () => void = () => {};

	write(id: string, parent_id: string | null, dead = false): void {
		this.rows.set(id, { id, name: `${id}-${++this.head}`, parent_id, seq: this.head, dead });
	}

	private reply(rows: Row[], next: string | null, more = {}): TreePage {
		const list = rows.map((r) =>
			r.dead
				? { id: r.id, deleted: true as const }
				: { id: r.id, name: r.name, parent_id: r.parent_id },
		);
		return {
			version: 1,
			head: this.head,
			next,
			folders: list,
			notes: [],
			attachments: [],
			...more,
		};
	}

	async page(cursor: string | null): Promise<TreePage> {
		this.calls.push("page");
		this.between();
		const [head, after] = cursor ? JSON.parse(cursor) : [this.head, ""];
		const live = [...this.rows.values()]
			.filter((r) => !r.dead && r.seq <= head && r.id > after)
			.sort((a, b) => (a.id < b.id ? -1 : 1));
		const rows = live.slice(0, this.limit);
		const next = live.length > this.limit ? JSON.stringify([head, rows.at(-1)?.id]) : null;
		return this.reply(rows, next);
	}

	async changes(since: number, cursor: string | null): Promise<TreePage> {
		this.calls.push("changes");
		this.between();
		if (since > this.head) {
			return this.reply([], null, { reset: true });
		}
		const from = cursor ? Number(cursor) : since;
		const all = [...this.rows.values()].filter((r) => r.seq > from).sort((a, b) => a.seq - b.seq);
		const rows = all.slice(0, this.limit);
		return this.reply(rows, all.length > this.limit ? String(rows.at(-1)?.seq) : null);
	}

	tree() {
		const live = [...this.rows.values()].filter((r) => !r.dead);
		return toVaultTree(
			live.map(({ id, name, parent_id }) => ({ kind: "folder", id, name, parent_id })),
		);
	}
}

let dbs = 0;
const stores: [string, () => Promise<TreeStore>][] = [
	["memory", async () => new MemoryTreeStore()],
	["IndexedDB", async () => (await IdbTreeStore.open(`t${++dbs}`)) as IdbTreeStore],
];

describe.each(stores)("syncTree on %s", (_name, open) => {
	let server: Server;
	let store: TreeStore;
	const copy = async () => toVaultTree(await store.rows());

	beforeEach(async () => {
		server = new Server();
		store = await open();
		for (const id of "abcdefgh") {
			server.write(id, id === "a" ? null : "a");
		}
	});

	it("walks once, then reads only changes", async () => {
		await syncTree(store, server);
		expect(await copy()).toEqual(server.tree());
		expect(server.calls).toEqual(["page", "page", "page", "changes"]);

		server.calls = [];
		server.write("b", null);
		server.write("c", "a", true);
		await syncTree(store, server);
		expect(server.calls).toEqual(["changes"]);
		expect(await copy()).toEqual(server.tree());
	});

	it("equals the server after random writes between pages", async () => {
		let seed = 7;
		const rand = (n: number) => {
			seed = (seed * 1_103_515_245 + 12_345) % 2_147_483_648;
			return Math.floor((seed / 2_147_483_648) * n);
		};
		const ids = "bcdefghijklmnop";
		let writes = 0;
		server.between = () => {
			if (writes-- > 0) {
				server.write(ids[rand(ids.length)] as string, rand(2) ? "a" : null, rand(3) === 0);
			}
		};
		for (let round = 0; round < 30; round++) {
			writes = 6;
			await syncTree(store, server);
			expect(await copy()).toEqual(server.tree());
		}
	});

	it("goes on where an interrupted walk stopped", async () => {
		let pages = 0;
		server.between = () => {
			if (++pages === 3) {
				throw new Error("offline");
			}
		};
		await expect(syncTree(store, server)).rejects.toThrow("offline");
		server.calls = [];
		await syncTree(store, server);
		expect(server.calls).toEqual(["page", "changes"]);
		expect(await copy()).toEqual(server.tree());
	});

	it("walks again after a week, drops what it missed, and shows the old copy meanwhile", async () => {
		await syncTree(store, server, { now: () => 0 });
		server.rows.delete("h"); // a row the feed never said was gone
		const seen: number[] = [];
		server.calls = [];
		server.between = () => {
			store.rows().then((r) => seen.push(r.length));
		};
		await syncTree(store, server, { now: () => REWALK_MS });
		expect(server.calls[0]).toBe("page");
		expect(seen.every((n) => n >= 7)).toBe(true);
		expect(await copy()).toEqual(server.tree());
	});

	it("walks again when the server is behind", async () => {
		await syncTree(store, server);
		server.head = 2;
		server.rows = new Map([...server.rows].filter(([, r]) => r.seq <= 2));
		await syncTree(store, server);
		expect(await copy()).toEqual(server.tree());
	});

	it("refuses a payload it does not know", async () => {
		server.page = async () => ({ ...(await new Server().page(null)), version: 2 });
		await expect(syncTree(store, server)).rejects.toThrow("payload version 2");
		expect(await store.rows()).toEqual([]);
	});
});

it("drops a row deleted before an interrupted first load resumes", async () => {
	const rows = new Map([
		["gone", { seq: 1, dead: false }],
		["kept", { seq: 2, dead: false }],
	]);
	let head = 2;
	let offline = true;
	const reply = (list: [string, { dead: boolean }][]): TreePage => ({
		version: 1,
		head,
		next: null,
		notes: [],
		attachments: [],
		folders: list.map(([id, r]) =>
			r.dead ? { id, deleted: true as const } : { id, name: id, parent_id: null },
		),
	});
	const live = () => reply([...rows].filter(([, r]) => !r.dead));
	const api: TreeApi = {
		top: () => Promise.resolve(live()),
		page: () => (offline ? Promise.reject(new Error("offline")) : Promise.resolve(live())),
		changes: (since) => Promise.resolve(reply([...rows].filter(([, r]) => r.seq > since))),
	};
	const store = new MemoryTreeStore();
	await expect(syncTree(store, api)).rejects.toThrow("offline");
	rows.set("gone", { seq: ++head, dead: true });
	offline = false;
	await syncTree(store, api);
	expect(toVaultTree(await store.rows()).folders.map((f) => f.name)).toEqual(["kept"]);
});
