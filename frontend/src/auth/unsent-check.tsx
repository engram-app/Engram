import { type ReactNode, useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import {
	Dialog,
	DialogContent,
	DialogDescription,
	DialogFooter,
	DialogHeader,
	DialogTitle,
} from "@/components/ui/dialog";
import { useT } from "@/i18n/locale-provider";
import { msg } from "@/i18n/msg";
import type { MsgKey } from "@/i18n/ui-text";
import { noteName } from "@/lib/note-name";
import { notify } from "@/lib/notify";
import { isSendingHeldOps, opPath, pendingOps, sendHeldOps } from "../crdt/held-ops";
import type { CrdtOp } from "../crdt/op-queue";
import { allSavedOps } from "../crdt/op-queue-persist";

/** How long a sign-out waits for changes that are being sent. */
const WAIT_MS = 5000;
const LOOK_AGAIN_MS = 200;
/** The dialog names this many notes and counts the rest. */
const MAX_NAMED = 5;
const SENDING_TOAST = "sending-unsent";

/** What a sign-out would delete, after a try to send it. */
async function unsentAfterTrying(onWait: () => void): Promise<CrdtOp[]> {
	sendHeldOps();
	const lookAgain = () => new Promise((r) => setTimeout(r, LOOK_AGAIN_MS));
	const end = Date.now() + WAIT_MS;
	if (isSendingHeldOps()) {
		onWait();
		while (isSendingHeldOps() && Date.now() < end) {
			await lookAgain();
		}
		await lookAgain(); // the saved list is written a moment after an op is delivered
	}
	// Saved too, not only pending: another vault's and another tab's go as well.
	const ops = [...pendingOps(), ...(await allSavedOps())];
	return [...new Map(ops.map((op) => [op.id, op])).values()];
}

function whatChanged(op: CrdtOp): MsgKey {
	if (op.kind === "delete") {
		return msg("Deleted");
	}
	if (op.genesis) {
		return msg("New note");
	}
	return op.kind === "text" ? msg("Edited") : msg("Renamed or moved");
}

/**
 * Signing out deletes everything this browser stores, also what the server never
 * got (#3226). `mayLeave` sends that first. If some is left, it asks, and answers
 * false when the user stays. Render `dialog` somewhere.
 */
export function useUnsentCheck(): { mayLeave: () => Promise<boolean>; dialog: ReactNode } {
	const { t, tn } = useT();
	const [left, setLeft] = useState<CrdtOp[]>([]);
	const [open, setOpen] = useState(false);
	const answer = useRef<((leave: boolean) => void) | null>(null);
	const checking = useRef(false);

	const mayLeave = async () => {
		if (checking.current) {
			return false; // a second tap: the first one goes on
		}
		checking.current = true;
		try {
			const ops = await unsentAfterTrying(() =>
				notify.loading(t("Sending your last changes…"), { id: SENDING_TOAST }),
			);
			notify.dismiss(SENDING_TOAST);
			if (ops.length === 0) {
				return true;
			}
			setLeft(ops);
			setOpen(true);
			return await new Promise<boolean>((resolve) => {
				answer.current = resolve;
			});
		} finally {
			checking.current = false;
		}
	};
	const close = (leave: boolean) => {
		setOpen(false);
		answer.current?.(leave);
		answer.current = null;
	};

	const more = left.length - MAX_NAMED;
	const dialog = (
		<Dialog open={open} onOpenChange={(next) => !next && close(false)}>
			<DialogContent className="max-h-[90dvh] overflow-y-auto sm:max-w-md">
				<DialogHeader>
					<DialogTitle>{t("Sign out and lose these changes?")}</DialogTitle>
					<DialogDescription>
						{t(
							"They were not sent to Engram yet and are only in this browser. Signing out deletes them.",
						)}
					</DialogDescription>
				</DialogHeader>
				<ul className="min-w-0 space-y-1 text-sm">
					{left.slice(0, MAX_NAMED).map((op) => (
						<li key={op.id} className="flex justify-between gap-4">
							<span className="truncate">{noteName(opPath(op) ?? "") || t("Untitled")}</span>
							<span className="shrink-0 text-muted-foreground">{t(whatChanged(op))}</span>
						</li>
					))}
					{more > 0 ? (
						<li className="text-muted-foreground">
							{tn({ one: "and {count} more", other: "and {count} more" }, more)}
						</li>
					) : null}
				</ul>
				<DialogFooter>
					<Button type="button" variant="destructive" onClick={() => close(true)}>
						{t("Sign out anyway")}
					</Button>
					<Button type="button" onClick={() => close(false)}>
						{t("Stay signed in")}
					</Button>
				</DialogFooter>
			</DialogContent>
		</Dialog>
	);
	return { mayLeave, dialog };
}
