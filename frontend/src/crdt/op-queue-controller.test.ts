import { describe, expect, it, vi } from "vitest";
import { CrdtOpError } from "../api/crdt-ops";
import type { CrdtOpChannel } from "./op-dispatch";
import type { CrdtOp } from "./op-queue";
import {
	CrdtOpQueueController,
	type CrdtOpQueueControllerDeps,
	OP_SAVED,
} from "./op-queue-controller";
import type { Persister } from "./op-queue-persist";

const memPersister = (): Persister => {
	let ops: CrdtOp[] = [];
	return {
		load: async () => ops,
		save: async (o) => {
			ops = o;
		},
		find: async () => "saved",
		ended: () => false,
		renew: () => undefined,
		adopt: async () => undefined,
		clear: async () => {
			ops = [];
		},
	};
};

let idc = 0;
function makeController(over: Partial<CrdtOpQueueControllerDeps> = {}) {
	idc = 0;
	const remapId = vi.fn();
	const onDropSurfaced = vi.fn();
	const onLimitSurfaced = vi.fn();
	const ctrl = new CrdtOpQueueController({
		channel: over.channel ?? (() => okChannel),
		remapId,
		onDropSurfaced,
		onLimitSurfaced,
		persister: over.persister ?? memPersister(),
		mintId: () => `op-${++idc}`,
		now: over.now ?? (() => 1000),
		tickMs: over.tickMs ?? 1_000_000, // never auto-tick; drive via joined()/enqueue kick
		queueOptions: over.queueOptions,
	});
	return { ctrl, remapId, onDropSurfaced, onLimitSurfaced };
}

const okChannel: CrdtOpChannel = {
	crdtCreate: async (docId: string) => docId, // echoes id (no adopt)
	crdtDelete: async (docId: string) => ({ doc_id: docId }),
};

describe("CrdtOpQueueController — settlement", () => {
	it("holds a create until joined, then resolves with the server id", async () => {
		const { ctrl } = makeController();
		const p = ctrl.enqueueCreate("a", "a.md");
		expect(ctrl.size()).toBe(1); // held — not joined
		let settled = false;
		p.then(() => {
			settled = true;
		});
		await Promise.resolve();
		expect(settled).toBe(false);

		await ctrl.joined();
		await expect(p).resolves.toBe("a");
		expect(ctrl.size()).toBe(0);
	});

	it("remaps the cache id and resolves with the server id on ADOPT", async () => {
		const adoptChannel: CrdtOpChannel = {
			crdtCreate: async () => "server-adopted",
			crdtDelete: async (d) => ({ doc_id: d }),
		};
		const { ctrl, remapId } = makeController({ channel: () => adoptChannel });
		await ctrl.joined();
		await expect(ctrl.enqueueCreate("local", "a.md")).resolves.toBe("server-adopted");
		expect(remapId).toHaveBeenCalledWith("local", "server-adopted");
	});

	it("resolves a delete once acked", async () => {
		const { ctrl } = makeController();
		await ctrl.joined();
		await expect(ctrl.enqueueDelete("a")).resolves.toEqual({ doc_id: "a" });
	});

	it("rejects with the server reason on a terminal failure and surfaces it", async () => {
		const terminalChannel: CrdtOpChannel = {
			crdtCreate: async () => {
				throw new CrdtOpError("id_conflict", "crdt_create");
			},
			crdtDelete: async (d) => ({ doc_id: d }),
		};
		const { ctrl, onDropSurfaced } = makeController({ channel: () => terminalChannel });
		await ctrl.joined();
		await expect(ctrl.enqueueCreate("a", "a.md")).rejects.toMatchObject({ reason: "id_conflict" });
		expect(onDropSurfaced).toHaveBeenCalledWith(
			expect.objectContaining({ docId: "a" }),
			"terminal",
		);
	});

	it("rejects the prior caller as superseded when a newer op replaces it", async () => {
		const { ctrl } = makeController();
		const create = ctrl.enqueueCreate("a", "a.md"); // held (not joined)
		const del = ctrl.enqueueDelete("a"); // supersedes the create
		await expect(create).rejects.toMatchObject({ reason: "superseded" });
		await ctrl.joined();
		await expect(del).resolves.toEqual({ doc_id: "a" });
	});

	it("an ack for a replaced op does not settle the newer op's caller", async () => {
		let ack: () => void = () => undefined;
		const slow: CrdtOpChannel = {
			crdtCreate: (id) =>
				new Promise((resolve) => {
					ack = () => resolve(id);
				}),
			crdtDelete: async (d) => ({ doc_id: d }),
		};
		const { ctrl } = makeController({ channel: () => slow });
		await ctrl.joined();
		const create = ctrl.enqueueCreate("a", "a.md", { genesis: true });
		const del = ctrl.enqueueDelete("a"); // while the create is on the wire
		await expect(create).rejects.toMatchObject({ reason: "superseded" });
		ack();
		await new Promise((r) => setTimeout(r, 0));
		await ctrl.joined();
		await expect(del).resolves.toEqual({ doc_id: "a" });
	});

	it("rejects a dropped op (overflow) and surfaces the drop", async () => {
		const { ctrl, onDropSurfaced } = makeController({ queueOptions: { maxQueue: 1 } });
		const first = ctrl.enqueueCreate("a", "a.md"); // held
		const second = ctrl.enqueueCreate("b", "b.md"); // overflow → evicts "a"
		await expect(first).rejects.toMatchObject({ reason: "overflow" });
		expect(onDropSurfaced).toHaveBeenCalledWith(
			expect.objectContaining({ docId: "a" }),
			"overflow",
		);
		// second still deliverable
		await ctrl.joined();
		await expect(second).resolves.toBe("b");
	});

	it("surfaces a plan-limit reject once and keeps the op pending (retryable)", async () => {
		const limitChannel: CrdtOpChannel = {
			crdtCreate: async () => {
				throw new CrdtOpError("notes_cap_reached", "crdt_create");
			},
			crdtDelete: async (d) => ({ doc_id: d }),
		};
		const { ctrl, onLimitSurfaced } = makeController({ channel: () => limitChannel });
		await ctrl.joined();
		const p = ctrl.enqueueCreate("a", "a.md");
		let settled = false;
		p.then(
			() => {
				settled = true;
			},
			() => {
				settled = true;
			},
		);
		await vi.waitFor(() =>
			expect(onLimitSurfaced).toHaveBeenCalledWith(
				expect.objectContaining({ docId: "a" }),
				"notes_cap_reached",
			),
		);
		expect(settled).toBe(false); // still pending, will retry
		expect(ctrl.size()).toBe(1);
	});

	it("stop() tells still-pending callers their op is saved", async () => {
		const { ctrl } = makeController();
		const p = ctrl.enqueueCreate("a", "a.md"); // held
		ctrl.stop();
		await expect(p).rejects.toMatchObject({ reason: OP_SAVED });
	});

	it("start() restores persisted ops", async () => {
		const persister = memPersister();
		await persister.save([
			{
				id: "op-x",
				kind: "create",
				docId: "x",
				payload: { path: "x.md" },
				enqueuedAt: 1000,
				attempts: 0,
			},
		]);
		const { ctrl } = makeController({ persister });
		await ctrl.start();
		expect(ctrl.size()).toBe(1);
		await ctrl.joined();
		expect(ctrl.size()).toBe(0); // delivered
		ctrl.stop();
	});
});

// #1430: a permanently refused crdt: join (onboarding_required, suspended,
// deleted) never reaches joined(), so held ops would sit pending forever while
// the UI shows optimistic success. refuse() must fail them loudly instead.
describe("CrdtOpQueueController — permanent join refusal (#1430)", () => {
	it("refuse() rejects held creates and deletes with the refusal reason", async () => {
		const { ctrl } = makeController();
		const c = ctrl.enqueueCreate("a", "a.md");
		const d = ctrl.enqueueDelete("b");
		ctrl.refuse("onboarding_required");
		await expect(c).rejects.toMatchObject({ reason: "onboarding_required", event: "crdt_create" });
		await expect(d).rejects.toMatchObject({ reason: "onboarding_required", event: "crdt_delete" });
		expect(ctrl.size()).toBe(0);
	});

	it("refuse() drops the persisted ops so a later join cannot resurrect them", async () => {
		const persister = memPersister();
		const { ctrl } = makeController({ persister });
		await ctrl.start();
		ctrl.enqueueCreate("a", "a.md").catch(() => {});
		ctrl.refuse("account_suspended");
		// persist is debounced (PERSIST_DELAY_MS = 1s), hence the wider wait.
		await vi.waitFor(async () => expect(await persister.load()).toEqual([]), { timeout: 3000 });
		ctrl.stop();
	});

	it("rejects an op enqueued while refused, without holding it", async () => {
		const { ctrl } = makeController();
		ctrl.refuse("account_deleted");
		await expect(ctrl.enqueueCreate("a", "a.md")).rejects.toBeInstanceOf(CrdtOpError);
		expect(ctrl.size()).toBe(0);
	});

	it("refuse() surfaces every discarded op, including a reloaded one with no caller", async () => {
		const persister = memPersister();
		await persister.save([
			{ id: "op-x", kind: "delete", docId: "x", payload: {}, enqueuedAt: 1000, attempts: 0 },
		]);
		const { ctrl, onDropSurfaced } = makeController({ persister });
		await ctrl.start();
		ctrl.refuse("account_suspended");
		expect(onDropSurfaced).toHaveBeenCalledWith(expect.objectContaining({ docId: "x" }), "refused");
		ctrl.stop();
	});

	it("ops persisted before a refusal are not restored by a start() that resolves after it", async () => {
		const persister = memPersister();
		await persister.save([
			{
				id: "op-x",
				kind: "create",
				docId: "x",
				payload: { path: "x.md" },
				enqueuedAt: 1000,
				attempts: 0,
			},
		]);
		const { ctrl, onDropSurfaced } = makeController({ persister });
		const started = ctrl.start(); // IndexedDB load still in flight
		ctrl.refuse("account_deleted");
		await started;
		expect(ctrl.size()).toBe(0);
		expect(onDropSurfaced).toHaveBeenCalledWith(expect.objectContaining({ docId: "x" }), "refused");
		ctrl.stop();
	});

	it("clearRefusal() accepts ops again before the handshake reaches joined()", async () => {
		const { ctrl } = makeController();
		ctrl.refuse("onboarding_required");
		ctrl.clearRefusal(); // join replied ok; status still "syncing"
		const p = ctrl.enqueueCreate("a", "a.md");
		expect(ctrl.size()).toBe(1); // held, not rejected
		await ctrl.joined();
		await expect(p).resolves.toBe("a");
	});

	describe.each(["onboarding_required", "account_suspended"])("%s and a new note", (reason) => {
		const genesis = { genesis: true } as const;
		/** What the server is asked to do from here on. */
		const recorder = () => {
			const sent: string[] = [];
			const channel: CrdtOpChannel = {
				...okChannel,
				crdtCreate: async (id, path) => {
					sent.push(`create ${id} ${path}`);
					return id;
				},
				crdtDelete: async (id) => {
					sent.push(`delete ${id}`);
					return { doc_id: id };
				},
			};
			return { sent, channel: () => channel };
		};

		it("keeps its create, also over a reload, and sends it once", async () => {
			const persister = memPersister();
			const first = makeController({ persister });
			await first.ctrl.start();
			const made = first.ctrl.enqueueCreate("a", "a.md", genesis);
			first.ctrl.refuse(reason);
			await expect(made).rejects.toMatchObject({ reason: OP_SAVED });
			first.ctrl.refuse(reason); // Phoenix rejoins every few seconds
			expect(first.onDropSurfaced).not.toHaveBeenCalled();
			first.ctrl.stop();

			const { sent, channel } = recorder();
			const { ctrl } = makeController({ persister, channel });
			const started = ctrl.start();
			ctrl.refuse(reason); // before the saved ops are there
			await started;
			expect(ctrl.pending()).toMatchObject([{ kind: "create", docId: "a", genesis: true }]);
			await ctrl.joined();
			await ctrl.joined();
			expect(sent).toEqual(["create a a.md"]);
			ctrl.stop();
		});

		it("takes a rename and a retry of it while refused, as one create", async () => {
			const { sent, channel } = recorder();
			const { ctrl } = makeController({ channel });
			ctrl.enqueueCreate("a", "a.md", genesis).catch(() => {});
			ctrl.refuse(reason);
			const saved = { reason: OP_SAVED };
			await expect(ctrl.enqueueCreate("a", "a.md", genesis)).rejects.toMatchObject(saved);
			await expect(ctrl.enqueueCreate("a", "b.md", { from: "a.md" })).rejects.toMatchObject(saved);
			expect(ctrl.pending()).toMatchObject([{ genesis: true, payload: { path: "b.md" } }]);
			await ctrl.joined();
			expect(new Set(sent)).toEqual(new Set(["create a b.md"]));
		});

		it.each(["before", "after"])("a delete made %s the refusal is kept", async (when) => {
			const { ctrl, onDropSurfaced } = makeController();
			ctrl.enqueueCreate("a", "a.md", genesis).catch(() => {});
			if (when === "after") {
				ctrl.refuse(reason);
			}
			const gone = ctrl.enqueueDelete("a");
			if (when === "before") {
				ctrl.refuse(reason);
			}
			await expect(gone).rejects.toMatchObject({ reason: OP_SAVED });
			expect(ctrl.pending()).toMatchObject([{ kind: "delete", docId: "a" }]);
			expect(onDropSurfaced).not.toHaveBeenCalled();
		});

		it("still refuses changes to a note the server has, and other new notes", async () => {
			const { ctrl } = makeController();
			ctrl.enqueueCreate("a", "a.md", genesis).catch(() => {});
			ctrl.refuse(reason);
			await expect(ctrl.enqueueDelete("old")).rejects.toMatchObject({ reason });
			await expect(ctrl.enqueueCreate("new", "n.md", genesis)).rejects.toMatchObject({ reason });
			expect(ctrl.pending().map((op) => op.docId)).toEqual(["a"]);
		});
	});

	it("a deleted account drops a new note too", async () => {
		const { ctrl } = makeController();
		const made = ctrl.enqueueCreate("a", "a.md", { genesis: true });
		ctrl.refuse("account_deleted");
		await expect(made).rejects.toMatchObject({ reason: "account_deleted" });
		expect(ctrl.size()).toBe(0);
	});

	it("a later successful join clears the refusal", async () => {
		const { ctrl } = makeController();
		ctrl.refuse("onboarding_required");
		await ctrl.joined();
		await expect(ctrl.enqueueCreate("a", "a.md")).resolves.toBe("a");
	});
});

// 2026-10-31 pool-starvation incident: a multi-select delete fires one
// enqueueDelete per id at once (useBatchDeleteNotes' Promise.all). The queue
// is what keeps that off the server: it sends one op at a time, and a busy
// or rate-limited reply is retried on backoff instead of failing the batch.
describe("CrdtOpQueueController: a burst of deletes", () => {
	async function drain(ctrl: CrdtOpQueueController, advance = () => {}) {
		for (let i = 0; ctrl.size() > 0 && i < 1000; i++) {
			advance();
			await ctrl.joined();
			// Let an in-flight flush (the enqueue's own kick) finish.
			await new Promise((r) => setTimeout(r, 1));
		}
	}

	it("sends 200 deletes one at a time", async () => {
		let inFlight = 0;
		let maxInFlight = 0;
		const channel: CrdtOpChannel = {
			...okChannel,
			crdtDelete: async (docId) => {
				inFlight += 1;
				maxInFlight = Math.max(maxInFlight, inFlight);
				await new Promise((r) => setTimeout(r, 0));
				inFlight -= 1;
				return { doc_id: docId };
			},
		};
		const { ctrl } = makeController({ channel: () => channel });
		await ctrl.joined();
		const ids = Array.from({ length: 200 }, (_, i) => `n${i}`);
		const all = Promise.all(ids.map((id) => ctrl.enqueueDelete(id)));
		await drain(ctrl);
		await expect(all).resolves.toHaveLength(200);
		expect(maxInFlight).toBe(1);
	});

	it.each(["rate_limited", "busy"])(
		"retries a %s delete instead of failing the batch",
		async (reason) => {
			let clock = 1000;
			const refused = new Set(["b"]);
			const channel: CrdtOpChannel = {
				...okChannel,
				crdtDelete: async (docId) => {
					if (refused.delete(docId)) {
						throw new CrdtOpError(reason, "crdt_delete");
					}
					return { doc_id: docId };
				},
			};
			const { ctrl, onDropSurfaced } = makeController({
				channel: () => channel,
				now: () => clock,
			});
			await ctrl.joined();
			const all = Promise.all(["a", "b", "c"].map((id) => ctrl.enqueueDelete(id)));
			await drain(ctrl, () => {
				clock += 60_000;
			});
			await expect(all).resolves.toEqual([{ doc_id: "a" }, { doc_id: "b" }, { doc_id: "c" }]);
			expect(onDropSurfaced).not.toHaveBeenCalled();
		},
	);
});

// The vault changes while the queue waits for its own saved list. Only the
// comparison with the channel in use catches that.
it("sends nothing on the channel of the vault that came after", async () => {
	let scope = "u:A";
	const sent: string[] = [];
	let open: () => void = () => undefined;
	const gate = new Promise<void>((r) => {
		open = r;
	});
	const queue = new CrdtOpQueueController({
		scope: "u:A",
		channel: () => ({
			scope,
			crdtCreate: async (id) => {
				sent.push(`${scope}/${id}`);
				return id;
			},
			crdtDelete: async (id) => ({ doc_id: id }),
		}),
		remapId: () => undefined,
		onDropSurfaced: () => undefined,
		onLimitSurfaced: () => undefined,
		persister: {
			load: async () => [],
			save: async () => undefined,
			find: async () => {
				await gate;
				return "saved";
			},
			ended: () => false,
			renew: () => undefined,
			adopt: async () => undefined,
			clear: async () => undefined,
		},
		mintId: () => "op1",
	});
	await queue.start();
	queue.enqueueCreate("n", "n.md", { genesis: true }).catch(() => undefined);
	const run = queue.joined();
	await Promise.resolve();
	queue.stop();
	scope = "u:B";
	open();
	await run;
	expect(sent).toEqual([]);
});

it("retries a failed op while the saved ones cannot be loaded", async () => {
	let tries = 0;
	const { ctrl } = makeController({
		tickMs: 20,
		now: Date.now,
		persister: { ...memPersister(), load: () => new Promise(() => undefined) },
		channel: () => ({
			crdtCreate: async (id) => {
				tries += 1;
				if (tries === 1) {
					throw new Error("timeout");
				}
				return id;
			},
			crdtDelete: async (id) => ({ doc_id: id }),
		}),
	});
	ctrl.start().catch(() => undefined);
	await ctrl.joined();
	expect(await ctrl.enqueueCreate("n", "n.md", { genesis: true })).toBe("n");
	expect(tries).toBe(2);
	ctrl.stop();
});
