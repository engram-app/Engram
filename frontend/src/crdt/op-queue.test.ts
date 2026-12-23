import { beforeEach, describe, expect, it, vi } from "vitest";
import {
	BASE_BACKOFF_MS,
	type CrdtOp,
	CrdtOpQueue,
	MAX_ATTEMPTS,
	type SendResult,
} from "./op-queue";

// Deterministic clock: tests advance `clock` and call tick()/onJoined() to drive
// retries — no real timers.
let clock = 0;
const now = () => clock;

function op(docId: string, kind: CrdtOp["kind"] = "create", enqueuedAt = clock): CrdtOp {
	return {
		id: `op-${docId}`,
		kind,
		docId,
		payload: { path: `${docId}.md` },
		enqueuedAt,
		attempts: 0,
	};
}

beforeEach(() => {
	clock = 0;
});

describe("CrdtOpQueue — enqueue-until-joined", () => {
	it("holds ops until joined, then flushes them FIFO", async () => {
		const sent: string[] = [];
		const send = vi.fn(async (o: CrdtOp): Promise<SendResult> => {
			sent.push(o.docId);
			return "ok";
		});
		const q = new CrdtOpQueue({ random: () => 0, send, now });

		q.enqueue(op("a"));
		q.enqueue(op("b"));
		expect(send).not.toHaveBeenCalled(); // held — not joined
		expect(q.size()).toBe(2);

		await q.onJoined();
		expect(sent).toEqual(["a", "b"]); // FIFO
		expect(q.size()).toBe(0); // acked → removed
	});

	it("does not send after onLeft until the next join", async () => {
		const send = vi.fn(async (): Promise<SendResult> => "ok");
		const q = new CrdtOpQueue({ random: () => 0, send, now });
		await q.onJoined();
		q.onLeft();
		q.enqueue(op("a"));
		await q.tick();
		expect(send).not.toHaveBeenCalled();
		await q.onJoined();
		expect(send).toHaveBeenCalledTimes(1);
	});
});

describe("CrdtOpQueue — ack + retry", () => {
	it("removes an op only on ok and fires onAck", async () => {
		const acked: string[] = [];
		const send = vi.fn(async (): Promise<SendResult> => "ok");
		const q = new CrdtOpQueue({ random: () => 0, send, now, onAck: (o) => acked.push(o.docId) });
		q.enqueue(op("a"));
		await q.onJoined();
		expect(acked).toEqual(["a"]);
		expect(q.size()).toBe(0);
	});

	it("retries a failed op with exponential backoff, keeping it queued", async () => {
		let result: SendResult = "error";
		const send = vi.fn(async (): Promise<SendResult> => result);
		const q = new CrdtOpQueue({ random: () => 0, send, now });
		q.enqueue(op("a"));

		await q.onJoined(); // attempt 1 fails
		expect(send).toHaveBeenCalledTimes(1);
		expect(q.size()).toBe(1); // still queued

		// Not yet due — backoff is BASE_BACKOFF_MS after the first failure.
		clock += BASE_BACKOFF_MS - 1;
		await q.tick();
		expect(send).toHaveBeenCalledTimes(1); // not due

		clock += 1; // now due
		result = "ok";
		await q.tick();
		expect(send).toHaveBeenCalledTimes(2);
		expect(q.size()).toBe(0);
	});

	it("treats timeout like a retryable error", async () => {
		let result: SendResult = "timeout";
		const send = vi.fn(async (): Promise<SendResult> => result);
		const q = new CrdtOpQueue({ random: () => 0, send, now });
		q.enqueue(op("a"));
		await q.onJoined();
		expect(q.size()).toBe(1);
		clock += BASE_BACKOFF_MS;
		result = "ok";
		await q.tick();
		expect(q.size()).toBe(0);
	});

	it("drops after MAX_ATTEMPTS failures with onDrop 'max-attempts'", async () => {
		const dropped: { docId: string; reason: string }[] = [];
		const send = vi.fn(async (): Promise<SendResult> => "error");
		const q = new CrdtOpQueue({
			random: () => 0,
			send,
			now,
			onDrop: (o, r) => dropped.push({ docId: o.docId, reason: r }),
			options: { opTtlMs: 10_000_000 }, // large TTL so only max-attempts can drop it
		});
		q.enqueue(op("a"));
		await q.onJoined();
		// Drive enough ticks (advancing past each backoff) to exhaust attempts.
		for (let i = 0; i < MAX_ATTEMPTS + 2; i++) {
			clock += 60_000; // past any backoff ceiling
			await q.tick();
		}
		expect(send).toHaveBeenCalledTimes(MAX_ATTEMPTS);
		expect(q.size()).toBe(0);
		expect(dropped).toEqual([{ docId: "a", reason: "max-attempts" }]);
	});
});

describe("CrdtOpQueue — coalesce + bounds", () => {
	it("coalesces one op per docId (delete supersedes a pending create)", async () => {
		const sent: CrdtOp[] = [];
		const send = vi.fn(async (o: CrdtOp): Promise<SendResult> => {
			sent.push(o);
			return "ok";
		});
		const q = new CrdtOpQueue({ random: () => 0, send, now });
		q.enqueue(op("a", "create"));
		q.enqueue(op("a", "delete")); // supersede
		expect(q.size()).toBe(1);
		await q.onJoined();
		expect(sent).toHaveLength(1);
		expect(sent[0]?.kind).toBe("delete");
	});

	it("drops the oldest pending op on overflow (onDrop 'overflow')", async () => {
		const dropped: string[] = [];
		const send = vi.fn(async (): Promise<SendResult> => "ok");
		const q = new CrdtOpQueue({
			random: () => 0,
			send,
			now,
			onDrop: (o, r) => r === "overflow" && dropped.push(o.docId),
			options: { maxQueue: 2 },
		});
		q.enqueue(op("a"));
		q.enqueue(op("b"));
		q.enqueue(op("c")); // overflow → evict oldest "a"
		expect(q.size()).toBe(2);
		expect(dropped).toEqual(["a"]);
	});
});

describe("CrdtOpQueue — TTL", () => {
	const queue = (dropped: string[], send = vi.fn(async (): Promise<SendResult> => "ok")) => ({
		send,
		q: new CrdtOpQueue({
			random: () => 0,
			send,
			now,
			onDrop: (o, r) => dropped.push(`${o.docId}:${r}`),
			options: { opTtlMs: 1000 },
		}),
	});

	it("does not count time without a connection", async () => {
		const dropped: string[] = [];
		const { q, send } = queue(dropped);
		q.enqueue(op("a", "create", 0));
		clock = 60_000;
		await q.onJoined();
		expect(send).toHaveBeenCalledTimes(1);
		expect(dropped).toEqual([]);
	});

	it("counts connected time on both sides of an outage", async () => {
		const dropped: string[] = [];
		const { q } = queue(
			dropped,
			vi.fn(async (): Promise<SendResult> => "error"),
		);
		await q.onJoined();
		q.enqueue(op("a", "create", clock));
		clock += 600;
		q.onLeft();
		clock += 60_000;
		await q.onJoined();
		expect(dropped).toEqual([]);
		clock += 500; // 1100 connected
		await q.tick();
		expect(dropped).toEqual(["a:ttl"]);
	});

	it("never drops a delete or a new note, whatever the limit", async () => {
		const dropped: string[] = [];
		const stuck: string[] = [];
		const q = new CrdtOpQueue({
			random: () => 0,
			send: async () => "error",
			now,
			onDrop: (o) => dropped.push(o.docId),
			onStuck: (o) => stuck.push(o.docId),
			options: { opTtlMs: 1000, maxAttempts: 2, maxQueue: 2 },
		});
		await q.onJoined();
		q.enqueue({ ...op("new", "create", clock), genesis: true });
		q.enqueue(op("gone", "delete", clock));
		q.enqueue(op("moved", "create", clock)); // over maxQueue, and nothing may go
		for (let i = 0; i < 6; i++) {
			clock += 60_000;
			await q.tick();
		}
		expect(dropped).toEqual(["moved"]);
		expect(stuck).toHaveLength(1); // one message, however many wait
		expect(q.size()).toBe(2);
	});
});

describe("CrdtOpQueue — load (restore)", () => {
	it("keeps old ops, resets attempts, and honors maxQueue", async () => {
		const dropped: { docId: string; reason: string }[] = [];
		const send = vi.fn(async (): Promise<SendResult> => "ok");
		clock = 10_000;
		const q = new CrdtOpQueue({
			random: () => 0,
			send,
			now,
			onDrop: (o, r) => dropped.push({ docId: o.docId, reason: r }),
			options: { opTtlMs: 5000, maxQueue: 2 },
		});
		q.load([
			{ ...op("old", "delete", 0), attempts: 4 }, // 10s old > 5s TTL
			{ ...op("x", "create", 8000), attempts: 4 },
			{ ...op("y", "create", 9000), attempts: 4 }, // over maxQueue → oldest move goes
		]);
		expect(dropped).toEqual([{ docId: "x", reason: "overflow" }]);
		// attempts reset → all deliver in one joined flush
		await q.onJoined();
		expect(send).toHaveBeenCalledTimes(2);
		expect(q.size()).toBe(0);
	});

	it("keeps an op made while the saved ones were loading", () => {
		const q = new CrdtOpQueue({ random: () => 0, send: async () => "ok", now });
		q.enqueue(op("a", "delete"));
		q.enqueue(op("b"));
		q.load([op("a", "create")]);
		expect(q.all().map((o) => `${o.docId}:${o.kind}`)).toEqual(["a:delete", "b:create"]);
	});
});

describe("CrdtOpQueue — a note this browser cannot read", () => {
	it("is retried with a growing wait and reported once, and never pauses the others", async () => {
		let clock = 0;
		const sent: string[] = [];
		const stuck = vi.fn();
		const q = new CrdtOpQueue({
			random: () => 0,
			now: () => clock,
			send: async (o) => {
				sent.push(o.docId);
				return o.docId === "a" ? "unread" : "ok";
			},
			onStuck: (o) => stuck(o.docId),
		});
		q.enqueue({ ...op("a"), kind: "text" });
		await q.onJoined();
		for (let i = 0; i < 300; i++) {
			clock += 500;
			await q.tick();
		}
		expect(sent.length).toBeGreaterThan(8);
		expect(sent.length).toBeLessThan(15); // 0.5, 1, 2 ... 30 s apart
		expect(stuck.mock.calls).toEqual([["a"]]);
		// `load` does not lift a pause, as a click would.
		q.load([op("b", "delete")]);
		await q.tick();
		expect(sent).toContain("b");
		expect(q.all().map((o) => o.docId)).toEqual(["a"]);
	});
});

describe("CrdtOpQueue — persistence", () => {
	it("debounces persist writes across rapid mutations", async () => {
		vi.useFakeTimers();
		try {
			const persist = vi.fn();
			const send = vi.fn(async (): Promise<SendResult> => "ok");
			const q = new CrdtOpQueue({ random: () => 0, send, now, persistDelayMs: 1000 });
			q.setPersist(persist);
			q.enqueue(op("a"));
			q.enqueue(op("b"));
			q.enqueue(op("c"));
			expect(persist).not.toHaveBeenCalled(); // debounced
			vi.advanceTimersByTime(1000);
			expect(persist).toHaveBeenCalledTimes(1);
			expect(persist.mock.calls[0]?.[0]).toHaveLength(3);
		} finally {
			vi.useRealTimers();
		}
	});
});

describe("CrdtOpQueue — dropAll (#1430 refusal)", () => {
	it("drops every pending op through onDrop with the given reason", () => {
		const dropped: [string, string][] = [];
		const q = new CrdtOpQueue({
			random: () => 0,
			send: async () => "ok",
			now,
			onDrop: (o, reason) => dropped.push([o.docId, reason]),
		});
		q.enqueue(op("a"));
		q.enqueue(op("b", "delete"));
		q.dropAll("refused");
		expect(dropped).toEqual([
			["a", "refused"],
			["b", "refused"],
		]);
		expect(q.size()).toBe(0);
	});
});

it("a rename that could not be checked keeps trying until it is too old", async () => {
	const dropped: string[] = [];
	const send = vi.fn(async (): Promise<SendResult> => "unread");
	const q = new CrdtOpQueue({ random: () => 0, send, now, onDrop: (_o, r) => dropped.push(r) });
	q.enqueue({ ...op("a"), from: ["old.md"] });
	await q.onJoined();
	for (; clock < 4 * 60_000; clock += 5000) {
		await q.tick();
	}
	expect(send.mock.calls.length).toBeGreaterThan(MAX_ATTEMPTS);
	expect(dropped).toEqual([]);
	clock += 2 * 60_000;
	await q.tick();
	expect(dropped).toEqual(["ttl"]);
});
