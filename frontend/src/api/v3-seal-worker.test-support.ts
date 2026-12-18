// Test support: a Worker shim for the v3 sealing worker. It runs the real
// worker side (`serveSeal`) in this process, against its own core, and
// passes every message through structured cloning with the sender's transfer
// list, as a real worker boundary does (a transferred buffer is detached on
// the sending side). The one exception is the File, kept by reference.
import type { SegmentCore } from "../lib/engram-core";
import { serveSeal, type WireRequest, type WireResponse, type WorkerScope } from "./v3-seal";

export class FakeSealWorker {
	onmessage: ((e: MessageEvent<WireResponse>) => void) | null = null;
	onerror: ((e: ErrorEvent) => void) | null = null;
	onmessageerror: ((e: MessageEvent) => void) | null = null;
	terminated = false;
	/** Buffers the worker side transferred back, per response. */
	readonly transferred: ArrayBuffer[][] = [];
	private readonly scope: WorkerScope;

	constructor(core: () => Promise<SegmentCore>) {
		const scope: WorkerScope = {
			onmessage: null,
			postMessage: (message, options) => {
				const transfer = (options.transfer ?? []).filter((t) => t instanceof ArrayBuffer);
				this.transferred.push(transfer);
				const data = structuredClone(message, options);
				queueMicrotask(() => {
					if (!this.terminated) {
						this.onmessage?.(new MessageEvent("message", { data }));
					}
				});
			},
		};
		serveSeal(scope, core);
		this.scope = scope;
	}

	postMessage(message: WireRequest): void {
		// The File handle crosses as itself: a browser clones a Blob by
		// reference, but this test DOM's Blob does not survive structuredClone.
		const { file, ...rest } = message.req;
		const data: WireRequest = { id: message.id, req: { ...structuredClone(rest), file } };
		queueMicrotask(() => this.scope.onmessage?.(new MessageEvent("message", { data })));
	}

	terminate(): void {
		this.terminated = true;
	}
}
