import { FileText, Paperclip, RotateCcw, Trash2 } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { useActiveVaultId } from "@/api/active-vault";
import { LimitExceededError } from "@/api/client";
import { ConfirmDialog } from "@/components/confirm-dialog";
import { Button } from "@/components/ui/button";
import { useStableT, useT } from "@/i18n/locale-provider";
import { msg } from "@/i18n/msg";
import type { MsgKey } from "@/i18n/ui-text";
import { formatDate } from "@/lib/format-date";
import { intlLocale } from "@/lib/intl-locale";
import { noteName } from "@/lib/note-name";
import { notify } from "@/lib/notify";
import { heading } from "@/lib/ui-classes";
import { DocumentSurface } from "@/viewer/document-surface";
import LoadingPane from "@/viewer/loading-pane";
import {
	type TrashItem,
	useEmptyTrash,
	useEraseTrashItem,
	useRestoreTrashItem,
	useTrash,
} from "./use-trash";

const DAY_MS = 86_400_000;

/** Why the server refused a restore or an erase (`error` of its reply), in words. */
const REFUSALS = new Map<string, MsgKey>([
	[
		"path_taken",
		msg("Its old folder already has an item with this name. Rename or move that one first."),
	],
	["expired", msg("It was in the trash too long and can't be restored.")],
	["unavailable", msg("It was in the trash too long and can't be restored.")],
	["not_found", msg("This item is not in the trash.")],
	["not_erased", msg("It is still in the trash. Try again in a moment.")],
]);

function TrashRow({
	item,
	now,
	onGone,
}: {
	item: TrashItem;
	/** When the list was read; days left are counted from it. */
	now: number;
	/** The row, and the button that had the focus, are about to go. */
	onGone: () => void;
}) {
	const { t, tn, renderedLocale } = useT();
	const { t: tLater } = useStableT();
	const restore = useRestoreTrashItem();
	const erase = useEraseTrashItem();
	const [asking, setAsking] = useState(false);
	const Icon = item.kind === "note" ? FileText : Paperclip;

	const fileName = item.path?.split("/").pop() ?? "";
	const unreadable = item.kind === "note" ? t("Unreadable note") : t("Unreadable file");
	const shownName = item.kind === "note" ? noteName(fileName) : fileName;
	const name = item.readable ? shownName : unreadable;
	const folder = item.path?.slice(0, -fileName.length - 1) || t("Vault root");
	const left = Math.ceil((Date.parse(item.expires_at) - now) / DAY_MS);

	const onError = (title: MsgKey) => (err: Error) => {
		// A 402 has already opened the upgrade dialog, which says it better.
		if (err instanceof LimitExceededError) {
			return;
		}
		notify.error(tLater(title, { name }), {
			description: tLater(REFUSALS.get(err.message) ?? msg("Try again in a moment.")),
		});
	};
	const onSuccess = (title: MsgKey) => () => {
		notify.success(tLater(title, { name }));
		onGone();
	};
	const busy = restore.isPending || erase.isPending;

	return (
		<li className="flex items-center gap-3 border-border border-b py-3 last:border-0">
			<Icon aria-hidden className="size-4 shrink-0 text-muted-foreground" />
			<article className="min-w-0 flex-1">
				{item.readable ? (
					<>
						<h2 translate="no" className="break-words font-medium text-foreground text-sm">
							{name}
						</h2>
						<p className="truncate text-muted-foreground text-xs">{folder}</p>
					</>
				) : (
					<>
						<h2 className="font-medium text-foreground text-sm">{name}</h2>
						<p className="text-muted-foreground text-xs">
							{t("Its name can't be read, so it can't be restored here.")}
						</p>
					</>
				)}
				<p className="mt-1 flex flex-wrap gap-x-3 text-muted-foreground text-xs">
					<time dateTime={item.deleted_at}>
						{t("Deleted {date}", {
							date: formatDate(item.deleted_at, intlLocale(renderedLocale)),
						})}
					</time>
					<time dateTime={item.expires_at}>
						{left > 1
							? tn({ one: "{count} day left", other: "{count} days left" }, left)
							: t("Less than 1 day left")}
					</time>
				</p>
			</article>
			<menu className="flex shrink-0 flex-col gap-2 sm:flex-row">
				{item.readable ? (
					<li>
						<Button
							variant="outline"
							className="w-full"
							aria-label={t("Restore {name}", { name })}
							disabled={busy}
							onClick={() =>
								restore.mutate(item, {
									onSuccess: onSuccess(msg("Restored {name}")),
									onError: onError(msg("Couldn't restore {name}")),
								})
							}
						>
							<RotateCcw aria-hidden />
							{t("Restore")}
						</Button>
					</li>
				) : null}
				<li>
					<Button
						variant="outline"
						className="w-full"
						aria-label={t("Delete {name} forever", { name })}
						disabled={busy}
						onClick={() => setAsking(true)}
					>
						<Trash2 aria-hidden />
						{t("Delete forever")}
					</Button>
				</li>
			</menu>
			<ConfirmDialog
				open={asking}
				onCancel={() => setAsking(false)}
				title={t("Delete {name} forever?", { name })}
				description={t(
					"It will be erased, and you can't restore it after this. Backups can still hold a copy for up to 90 days.",
				)}
				action={t("Delete forever")}
				onConfirm={() => {
					setAsking(false);
					erase.mutate(item, {
						onSuccess: onSuccess(msg("Deleted {name} forever")),
						onError: onError(msg("Couldn't delete {name}")),
					});
				}}
			/>
		</li>
	);
}

/** An "Empty trash" of this vault: the server works in the background, so this
 *  follows it through `trash` and says how it ended. In the component that
 *  reads `trash`: one render must never pair a finished request with the list
 *  from before it. */
function useEmptying(trash: ReturnType<typeof useTrash>) {
	const { t: tLater } = useStableT();
	const { mutate, reset, isPending, data } = useEmptyTrash();
	const emptying = trash.data?.pages[0]?.emptying ?? false;
	const items = trash.data?.pages.flatMap((page) => page.items) ?? [];
	// Set by a request made here, until its end was told below.
	const before = data?.before;
	const ended = before !== undefined && !emptying;
	// A further page holds older items than these, so it counts as left too, and
	// what the server gave up on may not be listed at all.
	const anyLeft =
		before !== undefined &&
		((trash.data?.pages[0]?.empty_failed ?? false) ||
			trash.hasNextPage ||
			items.some((i) => Date.parse(i.deleted_at) < Date.parse(before)));

	useEffect(() => {
		if (!ended) {
			return;
		}
		reset();
		if (anyLeft) {
			notify.error(tLater(msg("Couldn't empty the trash")), {
				description: tLater(msg("Some items are still in it. Try again in a moment.")),
			});
		} else {
			notify.success(tLater(msg("Emptied the trash")));
		}
	}, [ended, anyLeft, reset, tLater]);

	const start = () =>
		mutate(undefined, {
			onError: () =>
				notify.error(tLater(msg("Couldn't empty the trash")), {
					description: tLater(msg("Try again in a moment.")),
				}),
		});
	return { emptying, busy: emptying || isPending, start };
}

/** The button that empties the whole trash, and its confirm. */
function EmptyTrash({ busy, onConfirm }: { busy: boolean; onConfirm: () => void }) {
	const { t } = useT();
	const [asking, setAsking] = useState(false);

	return (
		<>
			<Button variant="outline" disabled={busy} onClick={() => setAsking(true)}>
				<Trash2 aria-hidden />
				{t("Empty trash")}
			</Button>
			<ConfirmDialog
				open={asking}
				onCancel={() => setAsking(false)}
				title={t("Empty the trash?")}
				description={t(
					"All deleted notes and files in this vault will be erased, and you can't restore them after this. Backups can still hold copies for up to 90 days.",
				)}
				action={t("Empty trash")}
				onConfirm={() => {
					setAsking(false);
					onConfirm();
				}}
			/>
		</>
	);
}

function VaultTrash() {
	const { t, tn } = useT();
	const trash = useTrash();
	const { emptying, busy, start } = useEmptying(trash);
	const title = useRef<HTMLHeadingElement>(null);

	if (trash.isPending) {
		return <LoadingPane />;
	}

	const items = trash.data?.pages.flatMap((page) => page.items) ?? [];
	const isEmpty = items.length === 0 && !trash.hasNextPage;
	const days = trash.data?.pages[0]?.retention_days;

	return (
		<DocumentSurface>
			<section aria-labelledby="trash-title" className="min-h-0 flex-1 overflow-y-auto p-4 sm:p-6">
				<header className="mb-4 flex flex-wrap items-start justify-between gap-3">
					<hgroup className="min-w-0 flex-1 basis-64">
						{/* Takes focus when a row, and its button, go away. */}
						<h1 id="trash-title" ref={title} tabIndex={-1} className={`${heading} outline-none`}>
							{t("Trash")}
						</h1>
						{days === undefined ? null : (
							<p className="mt-1 text-muted-foreground text-sm">
								{tn(
									{
										one: "Deleted notes stay here for {count} day. Attachments can go sooner.",
										other: "Deleted notes stay here for {count} days. Attachments can go sooner.",
									},
									days,
								)}
							</p>
						)}
					</hgroup>
					{isEmpty ? null : <EmptyTrash busy={busy} onConfirm={start} />}
				</header>
				{/* Always there, so a screen reader hears it start. */}
				<p role="status" className="text-muted-foreground text-sm">
					{emptying ? t("Emptying the trash. This can take a few minutes.") : null}
				</p>
				{trash.data && isEmpty ? (
					<section className="flex flex-col items-center gap-3 py-16 text-center">
						<Trash2 aria-hidden className="size-10 text-muted-foreground" />
						<p className="text-muted-foreground text-sm">{t("There are no deleted items.")}</p>
					</section>
				) : (
					<ul>
						{items.map((item) => (
							<TrashRow
								key={item.id}
								item={item}
								now={trash.dataUpdatedAt}
								onGone={() => title.current?.focus()}
							/>
						))}
					</ul>
				)}
				{trash.isError ? (
					<section role="alert" className="flex flex-col items-start gap-3 py-3">
						<p className="text-destructive text-sm">{t("Couldn't load the deleted items.")}</p>
						<Button
							variant="outline"
							onClick={() => (trash.isFetchNextPageError ? trash.fetchNextPage() : trash.refetch())}
						>
							{t("Try again")}
						</Button>
					</section>
				) : null}
				{trash.hasNextPage && !trash.isError ? (
					<Button
						variant="outline"
						className="mt-3"
						disabled={trash.isFetchingNextPage}
						onClick={() => trash.fetchNextPage()}
					>
						{trash.isFetchingNextPage ? t("Loading…") : t("Show more")}
					</Button>
				) : null}
			</section>
		</DocumentSurface>
	);
}

/** `/v/:slug/trash`: the vault's deleted notes and files, to restore or erase. */
export default function TrashPage() {
	// Keyed: a request is followed in the vault it was made in.
	return <VaultTrash key={useActiveVaultId()} />;
}
