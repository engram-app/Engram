// The page's side of v3 sealing: requests go to one shared module Worker
// (v3-seal.worker.ts) so compressing 8 MiB segments never stalls the page.
// Where a worker cannot run (no Worker, a failed start, a worker without its
// wasm core) the same code runs on the main thread, yielding between
// segments. Web-only: the plugin seals on its main thread.
import type { SegmentCore } from "../lib/engram-core";
import { rlog } from "../observability/remote-log";
import {
	CORE_UNAVAILABLE,
	fromWire,
	type LensRequest,
	type PartRequest,
	runSeal,
	type SealedV3Part,
	type SealRequest,
	v3Layout,
	type WireRequest,
	type WireResponse,
} from "./v3-seal";

/** A worker that sat idle this long is stopped, freeing its wasm memory. */
const IDLE_MS = 30_000;

/** A browser can kill a worker (out of memory) with no error event, leaving
 *  its requests unanswered forever. While any are held, the worker must
 *  answer within this base plus the held plaintext at the floor rate, or the
 *  page seals them. A slow worker that trips it only costs page sealing. */
const STALL_BASE_MS = 60_000;
/** The floor rate, in bytes per ms (1 MB/s, far below any real sealer). */
const STALL_MIN_BYTES_PER_MS = 1000;

interface Pending {
	req: SealRequest;
	/** Plaintext bytes the request reads, for the stall budget. */
	bytes: number;
	resolve: (v: number[] | SealedV3Part) => void;
	reject: (e: unknown) => void;
}

type WorkerLike = Pick<
	Worker,
	"postMessage" | "terminate" | "onmessage" | "onerror" | "onmessageerror"
>;

const defaultFactory = (): WorkerLike | null =>
	typeof Worker === "function"
		? new Worker(new URL("./v3-seal.worker.ts", import.meta.url), { type: "module" })
		: null;

let factory: () => WorkerLike | null = defaultFactory;
let worker: WorkerLike | null = null;
/** Set once a worker could not run: every later request seals on the page. */
let broken = false;
let nextId = 1;
/** The idle stop, or (while requests are held) the stall watchdog. */
let timer: ReturnType<typeof setTimeout> | undefined;
const pending = new Map<number, Pending>();

function stop(): void {
	clearTimeout(timer);
	worker?.terminate();
	worker = null;
}

/** Re-armed on every request and reply: with nothing in flight the worker
 *  stops after `IDLE_MS`; otherwise it must answer within the stall budget. */
function arm(core: SegmentCore): void {
	clearTimeout(timer);
	if (pending.size === 0) {
		timer = setTimeout(stop, IDLE_MS);
		return;
	}
	let bytes = 0;
	for (const p of pending.values()) {
		bytes += p.bytes;
	}
	timer = setTimeout(
		() => giveUp(core, "stalled", `held=${pending.size}`),
		STALL_BASE_MS + Math.ceil(bytes / STALL_MIN_BYTES_PER_MS),
	);
}

/** The plaintext a request reads: the whole file (pass 1) or its part. */
function bytesOf(core: SegmentCore, req: SealRequest): number {
	const { size } = req.file;
	const stride = req.op === "part" ? v3Layout(core, size)?.partSize : undefined;
	if (req.op === "lens" || stride === undefined) {
		return size;
	}
	return Math.min(size, (req.part.last + 1) * stride) - req.part.first * stride;
}

/** Seal on the page from now on. Logged once, so a worker broken in
 *  production (a CSP change, a bad chunk) shows up instead of hiding behind
 *  a slower page. */
function markBroken(reason: string, detail = ""): void {
	if (!broken) {
		rlog().warn(
			"attachments",
			`v3 seal worker unavailable, sealing on the page | reason=${reason} ${detail}`.trimEnd(),
		);
	}
	broken = true;
}

const errText = (e: unknown) =>
	e instanceof Error || e instanceof DOMException ? `${e.name}: ${e.message}` : String(e ?? "");

/** The worker failed as a whole: stop using it, and seal what it held on the page. */
function giveUp(core: SegmentCore, reason: string, detail?: string): void {
	markBroken(reason, detail);
	stop();
	const held = [...pending.values()];
	pending.clear();
	for (const p of held) {
		runSeal(core, p.req).then(p.resolve, p.reject);
	}
}

function started(core: SegmentCore): WorkerLike | null {
	if (broken) {
		return null;
	}
	if (worker) {
		return worker;
	}
	let w: WorkerLike | null;
	try {
		w = factory();
	} catch (e) {
		markBroken("start", errText(e));
		return null;
	}
	if (!w) {
		markBroken("no_worker");
		return null;
	}
	w.onmessage = ({ data }: MessageEvent<WireResponse>) => {
		const p = pending.get(data.id);
		if (!p) {
			return;
		}
		if (!data.ok && data.error.name === CORE_UNAVAILABLE) {
			giveUp(core, "core_unavailable");
			return;
		}
		pending.delete(data.id);
		arm(core);
		if (data.ok) {
			p.resolve(data.result);
		} else {
			p.reject(fromWire(data.error));
		}
	};
	w.onerror = (e) => {
		e.preventDefault?.();
		giveUp(core, "error", e.message);
	};
	// A reply that cannot be deserialized never reaches onmessage: without
	// this its upload would wait forever.
	w.onmessageerror = () => giveUp(core, "messageerror");
	worker = w;
	return w;
}

function run(core: SegmentCore, req: SealRequest): Promise<number[] | SealedV3Part> {
	const w = started(core);
	if (!w) {
		return runSeal(core, req);
	}
	const id = nextId++;
	return new Promise((resolve, reject) => {
		pending.set(id, { req, bytes: bytesOf(core, req), resolve, reject });
		arm(core);
		const msg: WireRequest = { id, req };
		try {
			w.postMessage(msg);
		} catch (e) {
			// The request cannot cross (a DataCloneError): the page seals it
			// and everything else still held.
			giveUp(core, "post", errText(e));
		}
	});
}

/** v3 pass 1: every segment's sealed length. */
export async function sealedLensOff(core: SegmentCore, file: Blob): Promise<number[]> {
	const req: LensRequest = { op: "lens", file };
	const out = await run(core, req);
	if (!Array.isArray(out)) {
		throw new TypeError("v3 pass 1 answered a part");
	}
	return out;
}

/** v3 pass 2 of one planned part. */
export async function sealPartOff(
	core: SegmentCore,
	req: Omit<PartRequest, "op">,
): Promise<SealedV3Part> {
	const out = await run(core, { op: "part", ...req });
	if (Array.isArray(out)) {
		throw new TypeError("v3 pass 2 answered lengths");
	}
	return out;
}

/** How a worker is made. `null`: never, seal on the page by choice, so
 *  nothing is logged (the upload widget, whose sandbox cannot load one).
 *  Omitted: the default. Resets the shared state, dropping any request still
 *  held. */
export function setSealWorkerFactory(f?: (() => WorkerLike | null) | null): void {
	stop();
	pending.clear();
	factory = f ?? defaultFactory;
	broken = f === null;
}

export { STALL_BASE_MS, STALL_MIN_BYTES_PER_MS };
