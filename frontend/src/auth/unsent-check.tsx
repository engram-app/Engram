import { lazy, Suspense, useEffect, useRef, useState } from "react";
import type { User } from "@/api/queries";
import { queryClient } from "@/api/query-client";
import { useT } from "@/i18n/locale-provider";
import { notify } from "@/lib/notify";
import { whenLoaded } from "@/lib/when-loaded";
import { isSendingHeldOps, pendingOps, sendHeldOps } from "../crdt/held-ops";
import type { CrdtOp } from "../crdt/op-queue";
import { savedOpsOf } from "../crdt/op-queue-persist";
import { captureError } from "../sentry";
import { useAuthAdapter } from "./use-auth-adapter";

// Lazy: the host mounts at the router root, and hardly anybody sees the dialog.
const loadDialog = () =>
	whenLoaded(import("./unsent-dialog")).then((m) => ({ default: m.UnsentDialog }));
const UnsentDialog = lazy(loadDialog);

/** How long a sign-out waits for changes that are being sent. */
const WAIT_MS = 5000;
const LOOK_AGAIN_MS = 200;
const SENDING_TOAST = "sending-unsent";

interface Host {
	/** Whether to go although `left` would be lost. Null: what is left is unknown. */
	ask: (left: CrdtOp[] | null) => Promise<boolean>;
	/** Changes are being sent, or no longer. */
	sending: (on: boolean) => void;
}
let host: Host | null = null;
let checking = false;

/** What a sign-out would delete, after a try to send it. Null if that is unknown. */
async function unsentAfterTrying(): Promise<CrdtOp[] | null> {
	sendHeldOps();
	const lookAgain = () => new Promise((r) => setTimeout(r, LOOK_AGAIN_MS));
	const end = Date.now() + WAIT_MS;
	if (isSendingHeldOps()) {
		host?.sending(true);
		while (isSendingHeldOps() && Date.now() < end) {
			await lookAgain();
		}
		await lookAgain(); // the saved list is written a moment after an op is delivered
		host?.sending(false);
	}
	// Saved too, not only pending: another vault's and another tab's go as well.
	const pending = pendingOps();
	const me = queryClient.getQueryData<{ user: User }>(["me"]);
	const saved = await savedOpsOf(me?.user.id);
	if (saved === null) {
		return pending.length > 0 ? pending : null;
	}
	return [...new Map([...pending, ...saved].map((op) => [op.id, op])).values()];
}

/**
 * Signing out deletes everything this browser stores, also what the server never
 * got (#3226). This sends that first. If some is left, it asks, and answers false
 * when the user stays.
 */
export async function mayLeave(): Promise<boolean> {
	if (checking) {
		return false; // a second tap: the first one goes on
	}
	checking = true;
	try {
		const left = await unsentAfterTrying();
		if (left?.length === 0) {
			return true;
		}
		if (!host) {
			captureError(new Error("sign-out question without UnsentCheckHost"));
			return false; // cannot ask, so nothing is deleted
		}
		return await host.ask(left);
	} finally {
		checking = false;
	}
}

/** Sign out as the user's own choice. Every such button uses this; a sign-out that
 *  must happen (account deleted, session refused) calls the adapter's `logout`. */
export function useSignOut(): () => Promise<void> {
	const { logout } = useAuthAdapter();
	return async () => {
		if (await mayLeave()) {
			await logout();
		}
	};
}

/** Shows the question. Mounted once above all layouts, so it outlives the menu the
 *  sign-out was clicked in. */
export function UnsentCheckHost() {
	const { t } = useT();
	const [question, setQuestion] = useState<{
		left: CrdtOp[] | null;
		answer: (leave: boolean) => void;
	} | null>(null);
	const open = useRef<((leave: boolean) => void) | null>(null);

	useEffect(() => {
		const mine: Host = {
			ask: (left) =>
				new Promise((resolve) => {
					const answer = (leave: boolean) => {
						setQuestion(null);
						open.current = null;
						resolve(leave);
					};
					open.current = answer;
					setQuestion({ left, answer });
				}),
			sending: (on) =>
				on
					? notify.loading(t("Sending your last changes…"), { id: SENDING_TOAST })
					: notify.dismiss(SENDING_TOAST),
		};
		host = mine;
		return () => {
			if (host === mine) {
				host = null;
			}
		};
	}, [t]);
	useEffect(() => {
		// The question comes up when there is no connection to load it over.
		loadDialog().catch((err) => {
			console.warn("[unsent-dialog] chunk warm-up failed (non-fatal):", err);
		});
		// Gone without an answer: the user stays, and can be asked again.
		return () => open.current?.(false);
	}, []);

	return question ? (
		<Suspense fallback={null}>
			<UnsentDialog left={question.left} onAnswer={question.answer} />
		</Suspense>
	) : null;
}
