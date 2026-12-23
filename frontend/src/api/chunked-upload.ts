import { accountEnded } from "./account-work";
import { sleep } from "./backoff";
import { ApiError, api, LimitExceededError } from "./client";
import { superseded } from "./direct-transfer-core/core";
import type { AttachmentSummary } from "./queries";
import { withVault } from "./request-vault";

const MAX_RETRIES = 3;

interface Opts {
	onProgress?: (done: number, total: number) => void;
	/** Called before each wait-and-retry, with the failure being retried. */
	onRetry?: (err: unknown) => void;
	signal?: AbortSignal;
	/** First retry delay; doubles per attempt. A 503 `retry-after` wins. */
	backoffMs?: number;
	/** The vault the file was picked for. Without it, the active one. */
	vaultId?: string | null;
}

/** 4xx means the request itself is wrong, so resending cannot help. Network
 *  errors (TypeError), 5xx, 408 and 429 are transient. */
function isTerminal(err: unknown): boolean {
	if (err instanceof Error && err.name === "AbortError") {
		return true;
	}
	if (err instanceof Error && err.name === "LimitExceededError") {
		return true;
	}
	return (
		err instanceof ApiError &&
		err.status >= 400 &&
		err.status < 500 &&
		err.status !== 408 &&
		err.status !== 429
	);
}

function delayFor(err: unknown, attempt: number, backoffMs: number): number {
	if (err instanceof ApiError && err.retryAfterS !== undefined) {
		return err.retryAfterS * 1000;
	}
	return backoffMs * 2 ** attempt;
}

/**
 * Upload `file` through the resumable parts protocol. The server picks the part
 * size. Every request retries transient failures (3 times, backing off). After a
 * failed part or a failed complete the server is asked which parts it holds, so
 * only missing parts are sent again. Complete is idempotent on the server: a
 * status that says `completed` resolves with one more complete. A failure drops
 * the server session, best effort, except when a complete attempt may have
 * committed (outcome unknown). `attachment` is null only when a complete whose
 * answer was lost committed and a later write has replaced the file since
 * (404 `upload_superseded`): done, the newer write stands.
 */
export async function uploadInParts(
	file: File,
	path: string,
	opts: Opts = {},
): Promise<{ attachment: AttachmentSummary | null }> {
	const { onProgress, onRetry, signal, backoffMs = 500, vaultId = null } = opts;
	const { upload_id, part_size, part_count } = await start();
	const base = `/attachment-uploads/${upload_id}`;
	let completeOutcomeUnknown = false;

	/** Wait out a retryable failure, or rethrow when it is terminal or retries ran out. */
	async function backOff(err: unknown, attempt: number, terminal = isTerminal): Promise<void> {
		if (terminal(err) || attempt >= MAX_RETRIES) {
			throw err;
		}
		onRetry?.(err);
		await sleep(delayFor(err, attempt, backoffMs), signal);
	}

	/** Opens the session. Only 429 `too_many_uploads` (the user holds the most
	 *  open sessions allowed) is retried: a slot frees when one completes. Any
	 *  other failure is final here, since a start whose answer was lost may have
	 *  opened a session, and a resend would hold a second slot. */
	async function start(): Promise<{ upload_id: string; part_size: number; part_count: number }> {
		for (let attempt = 0; ; attempt++) {
			try {
				return await withVault(vaultId, () =>
					api.post(
						"/attachment-uploads",
						{
							path,
							size_bytes: file.size,
							mtime: Math.floor(file.lastModified / 1000),
							mime_type: file.type || undefined,
						},
						{ signal },
					),
				);
			} catch (err) {
				await backOff(err, attempt, (e) => !(e instanceof ApiError && e.status === 429));
			}
		}
	}

	/** `completed`: complete already committed; complete again returns the attachment. */
	async function status(): Promise<{ done: number[]; completed?: boolean }> {
		signal?.throwIfAborted();
		for (let attempt = 0; ; attempt++) {
			try {
				return await withVault(vaultId, () =>
					api.get<{ done: number[]; completed?: boolean }>(base),
				);
			} catch (err) {
				await backOff(err, attempt);
			}
		}
	}

	async function putPart(n: number): Promise<void> {
		const body = file.slice((n - 1) * part_size, n * part_size);
		for (let attempt = 0; ; attempt++) {
			try {
				await withVault(vaultId, () => api.putRaw(`${base}/parts/${n}`, body, { signal }));
				return;
			} catch (err) {
				await backOff(err, attempt);
				if ((await status()).done.includes(n)) {
					return;
				}
			}
		}
	}

	// 409 missing_parts is the one 4xx that resending fixes.
	const isMissingParts = (err: unknown) => err instanceof ApiError && err.status === 409;
	const isNotFound = (err: unknown) => err instanceof ApiError && err.status === 404;
	const terminalOnComplete = (err: unknown) => isTerminal(err) && !isMissingParts(err);
	/** One complete. The core's superseded rule, shared with the direct
	 *  route: committed, then replaced by a later write, so done. */
	async function postComplete(): Promise<{ attachment: AttachmentSummary | null }> {
		try {
			return await withVault(vaultId, () =>
				api.post<{ attachment: AttachmentSummary }>(`${base}/complete`, undefined, {
					signal,
				}),
			);
		} catch (err) {
			if (err instanceof ApiError && superseded({ status: err.status, error: err.message })) {
				return { attachment: null };
			}
			throw err;
		}
	}

	async function complete(): Promise<{ attachment: AttachmentSummary | null }> {
		// Sticky: an attempt that ended with no answer may still be committing
		// on the server after a later status check said the session was open.
		let earlierAttemptUnanswered = false;
		for (let attempt = 0; ; attempt++) {
			try {
				return await postComplete();
			} catch (err) {
				// A refusal with a status proves nothing committed; anything else may have.
				completeOutcomeUnknown = !(err instanceof ApiError || err instanceof LimitExceededError);
				// A 404 after an attempt that may have committed is not a verdict
				// yet: one final status check below decides.
				if (earlierAttemptUnanswered && isNotFound(err)) {
					earlierAttemptUnanswered = false;
				} else {
					earlierAttemptUnanswered ||= completeOutcomeUnknown;
					await backOff(err, attempt, terminalOnComplete);
				}
				const { done, completed } = await status();
				// Committed (perhaps by an attempt whose response was lost): a
				// repeat complete returns the attachment.
				if (completed) {
					return await postComplete();
				}
				// The session answered open, so complete did not commit it.
				completeOutcomeUnknown = false;
				for (let n = 1; n <= part_count; n++) {
					if (!done.includes(n)) {
						await putPart(n);
					}
				}
			}
		}
	}

	try {
		for (let n = 1; n <= part_count; n++) {
			await putPart(n);
			onProgress?.(Math.min(n * part_size, file.size), file.size);
		}
		return await complete();
	} catch (err) {
		if (!(completeOutcomeUnknown || accountEnded(signal))) {
			// The original error is what the caller needs; a failed cleanup must not replace it.
			await withVault(vaultId, () => api.del(base)).catch(() => undefined);
		}
		throw err;
	}
}
