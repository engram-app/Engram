import { useRef } from "react";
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
import { opPath } from "../crdt/held-ops";
import type { CrdtOp } from "../crdt/op-queue";

/** This many notes are named, and the rest is counted. */
const MAX_NAMED = 5;

function whatChanged(op: CrdtOp): MsgKey {
	if (op.kind === "delete") {
		return msg("Deleted");
	}
	if (op.genesis) {
		return msg("New note");
	}
	return op.kind === "text" ? msg("Edited") : msg("Renamed or moved");
}

/** Asks whether to sign out although `left` would be lost. Null: that could not be
 *  found out. */
export function UnsentDialog({
	left,
	onAnswer,
}: {
	left: CrdtOp[] | null;
	onAnswer: (leave: boolean) => void;
}) {
	const { t, tn } = useT();
	const stay = useRef<HTMLButtonElement>(null);
	const more = (left?.length ?? 0) - MAX_NAMED;

	return (
		<Dialog open onOpenChange={(open) => !open && onAnswer(false)}>
			<DialogContent
				className="max-h-[90dvh] overflow-y-auto sm:max-w-md"
				onOpenAutoFocus={(e) => {
					// It can open while the user types: the next key must not sign them out.
					e.preventDefault();
					stay.current?.focus();
				}}
			>
				<DialogHeader>
					<DialogTitle>
						{left ? t("Sign out and lose these changes?") : t("Sign out anyway?")}
					</DialogTitle>
					<DialogDescription>
						{left
							? t(
									"They were not sent to Engram yet and are only in this browser. Signing out deletes them.",
								)
							: t(
									"This browser may hold changes that were not sent to Engram yet. Signing out deletes them.",
								)}
					</DialogDescription>
				</DialogHeader>
				{left ? (
					<ul className="min-w-0 space-y-1 text-sm">
						{left.slice(0, MAX_NAMED).map((op) => (
							<li key={op.id} className="flex justify-between gap-4">
								<span className="truncate">{noteName(opPath(op) ?? "") || t("Untitled")}</span>
								<span className="shrink-0 text-muted-foreground">{t(whatChanged(op))}</span>
							</li>
						))}
						{more > 0 ? (
							<li className="text-muted-foreground">
								{tn({ one: "And {count} other note", other: "And {count} other notes" }, more)}
							</li>
						) : null}
					</ul>
				) : null}
				<DialogFooter>
					<Button type="button" variant="destructive" onClick={() => onAnswer(true)}>
						{t("Sign out anyway")}
					</Button>
					<Button ref={stay} type="button" onClick={() => onAnswer(false)}>
						{t("Stay signed in")}
					</Button>
				</DialogFooter>
			</DialogContent>
		</Dialog>
	);
}
