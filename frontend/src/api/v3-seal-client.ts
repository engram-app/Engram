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
	type WireRequest,
	type WireResponse,
} from "./v3-seal";

/** A worker that sat idle this long is stopped, freeing its wasm memory. */
const IDLE_MS = 30_000;

interface Pending {
	req: SealRequest;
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
let idle: ReturnType<typeof setTimeout> | undefined;
const pending = new Map<number, Pending>();

function stop(): void {
	clearTimeout(idle);
	worker?.terminate();
	worker = null;
}

/** Stop the worker once nothing is in flight for `IDLE_MS`. */
function armIdle(): void {
	clearTimeout(idle);
	if (pending.size === 0) {
		idle = setTimeout(stop, IDLE_MS);
	}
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
		armIdle();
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
	clearTimeout(idle);
	const id = nextId++;
	return new Promise((resolve, reject) => {
		pending.set(id, { req, resolve, reject });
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

/** Test seam: how a worker is made (null: none). Resets the shared state. */
export function setSealWorkerFactory(f?: () => WorkerLike | null): void {
	stop();
	factory = f ?? defaultFactory;
	broken = false;
}
