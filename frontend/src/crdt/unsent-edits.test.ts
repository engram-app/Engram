import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { CrdtOpError } from "../api/crdt-ops";
import { type CrdtOp, CrdtOpQueue } from "./op-queue";
import { CrdtOpQueueController } from "./op-queue-controller";
import { UnsentEdits } from "./unsent-edits";

const TEN_MINUTES = 10 * 60_000;

beforeEach(() => vi.useFakeTimers());
afterEach(() => vi.useRealTimers());

/** How often the whole note goes out in ten minutes of typing. */
async function wholeNoteSends(answer: {
	afterMs: number;
	error?: string;
	/** Only the first edit is refused. */
	refuseFirst?: boolean;
}) {
	let sends = 0;
	const reply = () =>
		new Promise<void>((resolve, reject) => {
			const { error, afterMs } = answer;
			setTimeout(() => (error ? reject(new CrdtOpError(error, "crdt_msg")) : resolve()), afterMs);
		});
	let ids = 0;
	const queue = new CrdtOpQueueController({
		channel: () => ({
			crdtCreate: async (id) => id,
			crdtDelete: async (id) => ({ doc_id: id }),
			sendText: () => {
				sends += 1;
				return reply();
			},
		}),
		remapId: () => undefined,
		onDropSurfaced: () => undefined,
		onLimitSurfaced: () => undefined,
		persister: {
			load: async () => [],
			save: async () => undefined,
			find: async () => "saved",
			ended: () => false,
			renew: () => undefined,
			adopt: async () => undefined,
			clear: async () => undefined,
		},
		mintId: () => `op-${++ids}`,
	});
	await queue.start();
	await queue.joined();
	const edits = new UnsentEdits({
		isLive: () => true,
		owe: (id, _before, when) => queue.oweText(id, () => ({ path: "a.md", base: "" }), when),
		postpone: (op, ms) => queue.postpone(op, ms),
		withdraw: (op) => queue.withdraw(op),
	});
	for (let t = 0; t < TEN_MINUTES; t += 200) {
		const answered = edits.sent("a", new Map());
		reply().then(
			() => answered(!(answer.refuseFirst && t === 0)),
			() => answered(false),
		);
		await vi.advanceTimersByTimeAsync(200);
	}
	edits.stop();
	queue.stop();
	return sends;
}

it.each([
	{ server: "gives no answer", answer: { afterMs: 10_000, error: "timeout" }, most: 15 },
	{ server: "is busy", answer: { afterMs: 300, error: "busy" }, most: 15 },
	{ server: "answers after 4 seconds", answer: { afterMs: 4000 }, most: 0 },
	{ server: "answers at once", answer: { afterMs: 50 }, most: 0 },
	{ server: "refuses one edit", answer: { afterMs: 2000, refuseFirst: true }, most: 2 },
])("typing for 10 minutes while the server $server: at most $most whole notes", async (c) => {
	expect(await wholeNoteSends(c.answer)).toBeLessThanOrEqual(c.most);
});

it("a saved edit that loads late is not withdrawn with a newer one", () => {
	const queue = new CrdtOpQueue({ send: async () => "ok", now: () => 0 });
	const text = { kind: "text", docId: "a", payload: {}, edit: true, enqueuedAt: 0, attempts: 0 };
	const newer = { ...text, id: "newer" } as CrdtOp;
	queue.owe(newer, 0);
	queue.load([{ ...text, id: "saved" } as CrdtOp]);
	queue.withdraw(newer);
	expect(queue.all()).toMatchObject([{ id: "saved" }]);
});

it("an edit joined with a rename keeps what the text was before it", () => {
	const op = (more: Partial<CrdtOp>): CrdtOp => ({
		id: "1",
		kind: "text",
		docId: "a",
		payload: { path: "a.md" },
		enqueuedAt: 0,
		attempts: 0,
		...more,
	});
	const edit = op({ edit: true, base: "AAAA" });
	const rename = op({ id: "2", kind: "create", from: ["b.md"] });
	for (const ops of [
		[edit, rename],
		[rename, edit],
	]) {
		const queue = new CrdtOpQueue({ send: async () => "ok", now: () => 0 });
		for (const o of ops) {
			queue.enqueue({ ...o });
		}
		expect(queue.all()).toMatchObject([
			{ kind: "create", owesText: true, edit: true, base: "AAAA" },
		]);
	}
});
