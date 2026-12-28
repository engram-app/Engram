import { FileText, Paperclip, RotateCcw, Trash2 } from "lucide-react";
import { useRef } from "react";
import { ApiError } from "@/api/client";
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
import { type TrashItem, useRestoreTrashItem, useTrash } from "./use-trash";

const DAY_MS = 86_400_000;

/** Why the server refused a restore (`error` of its reply), in words. */
const REFUSALS = new Map<string, MsgKey>([
	[
		"path_taken",
		msg("Its old folder already has an item with this name. Rename or move that one first."),
	],
	["expired", msg("It was in the trash too long and can't be restored.")],
	["unavailable", msg("It was in the trash too long and can't be restored.")],
	["not_found", msg("It is no longer in the trash.")],
]);

function TrashRow({
	item,
	now,
	onRestored,
}: {
	item: TrashItem;
	/** When the list was read; days left are counted from it. */
	now: number;
	onRestored: () => void;
}) {
	const { t, tn, renderedLocale } = useT();
	const { t: stableT } = useStableT();
	const restore = useRestoreTrashItem();
	const Icon = item.kind === "note" ? FileText : Paperclip;

	const fileName = item.path?.split("/").pop() ?? "";
	const name = item.kind === "note" ? noteName(fileName) : fileName;
	const folder = item.path?.slice(0, -fileName.length - 1) || t("Vault root");
	const left = Math.ceil((Date.parse(item.expires_at) - now) / DAY_MS);

	const onError = (err: Error) => {
		// A 402 has already opened the upgrade dialog, which says it better.
		if (err instanceof ApiError && err.status === 402) {
			return;
		}
		notify.error(stableT("Couldn't restore {name}", { name }), {
			description: stableT(REFUSALS.get(err.message) ?? msg("Try again in a moment.")),
		});
	};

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
						<h2 className="font-medium text-foreground text-sm">
							{item.kind === "note" ? t("Unreadable note") : t("Unreadable file")}
						</h2>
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
							: t("Less than a day left")}
					</time>
				</p>
			</article>
			{item.readable ? (
				<Button
					variant="outline"
					size="sm"
					className="pointer-coarse:h-10"
					aria-label={t("Restore {name}", { name })}
					disabled={restore.isPending}
					onClick={() =>
						restore.mutate(item, {
							onSuccess: () => {
								notify.success(stableT("Restored {name}", { name }));
								onRestored();
							},
							onError,
						})
					}
				>
					<RotateCcw aria-hidden />
					{t("Restore")}
				</Button>
			) : null}
		</li>
	);
}

/** `/v/:slug/trash`: the vault's deleted notes and files, each with a Restore. */
export default function TrashPage() {
	const { t, tn } = useT();
	const trash = useTrash();
	const title = useRef<HTMLHeadingElement>(null);

	if (trash.isPending) {
		return <LoadingPane />;
	}

	const items = trash.data?.pages.flatMap((page) => page.items) ?? [];
	const days = trash.data?.pages[0]?.retention_days;

	return (
		<DocumentSurface>
			<section aria-labelledby="trash-title" className="min-h-0 flex-1 overflow-y-auto p-4 sm:p-6">
				<header className="mb-4">
					{/* Takes focus when a restored row, and its button, go away. */}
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
				</header>
				{trash.data && items.length === 0 && !trash.hasNextPage ? (
					<section className="flex flex-col items-center gap-3 py-16 text-center">
						<Trash2 aria-hidden className="size-10 text-muted-foreground" />
						<p className="text-muted-foreground text-sm">{t("Trash is empty.")}</p>
					</section>
				) : (
					<ul>
						{items.map((item) => (
							<TrashRow
								key={item.id}
								item={item}
								now={trash.dataUpdatedAt}
								onRestored={() => title.current?.focus()}
							/>
						))}
					</ul>
				)}
				{trash.isError ? (
					<section role="alert" className="flex flex-col items-start gap-3 py-3">
						<p className="text-destructive text-sm">{t("Couldn't load your trash.")}</p>
						<Button
							variant="outline"
							onClick={() => (trash.data ? trash.fetchNextPage() : trash.refetch())}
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
