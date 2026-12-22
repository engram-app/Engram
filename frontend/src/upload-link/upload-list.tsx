import { type ReactNode, useEffect, useRef, useState } from "react";
import { ListScrollArea } from "@/components/list-scroll-area";
import { Button } from "@/components/ui/button";
import { useT } from "@/i18n/locale-provider";
import { useTouch } from "./chat-parts";

/** One file's place in the list: which rows matter most when few fit. */
interface ListItem {
	id: number;
	state: "queued" | "uploading" | "done" | "failed";
	row: ReactNode;
}

const ROWS_IN_CHAT = 5;
/** A chat row's height (the one uploading is 10 px taller), and the most the
 *  box has around the rows, those 10 px included. */
const CHAT_ROW_PX = 53;
const CHAT_REST_PX = 180;
const PRIORITY = { uploading: 0, failed: 1, queued: 2, done: 3 } as const;

/** Keys that scroll a focused list. */
const SCROLL_KEYS = new Set(["ArrowUp", "ArrowDown", "PageUp", "PageDown", "Home", "End", " "]);

/** Keeps the row being uploaded in view, until the user scrolls the list
 *  themselves. A new batch (`batch` changes) follows again. */
function useFollow(activeId: number | undefined, batch: number) {
	const viewport = useRef<HTMLDivElement>(null);
	const userScrolled = useRef(false);

	useEffect(() => {
		const root = viewport.current?.parentElement;
		if (!root) {
			return;
		}
		const stop = () => {
			userScrolled.current = true;
		};
		const onKey = (e: KeyboardEvent) => {
			if (e.target === viewport.current && SCROLL_KEYS.has(e.key)) {
				stop();
			}
		};
		const onPointer = (e: PointerEvent) => {
			if (e.target instanceof Element && e.target.closest("[data-slot=scroll-area-scrollbar]")) {
				stop();
			}
		};
		root.addEventListener("wheel", stop, { passive: true });
		root.addEventListener("touchmove", stop, { passive: true });
		root.addEventListener("keydown", onKey);
		root.addEventListener("pointerdown", onPointer);
		return () => {
			root.removeEventListener("wheel", stop);
			root.removeEventListener("touchmove", stop);
			root.removeEventListener("keydown", onKey);
			root.removeEventListener("pointerdown", onPointer);
		};
	}, []);

	const lastBatch = useRef(batch);
	useEffect(() => {
		if (lastBatch.current !== batch) {
			lastBatch.current = batch;
			userScrolled.current = false;
		}
		if (activeId !== undefined && !userScrolled.current) {
			viewport.current
				?.querySelector(`[data-row="${activeId}"]`)
				?.scrollIntoView({ block: "nearest" });
		}
	}, [activeId, batch]);

	return viewport;
}

/** The page's list: scrolls inside the card, like the consent screen's vaults. */
function ScrollingList({ items, batch }: { items: ListItem[]; batch: number }) {
	const { t } = useT();
	const viewport = useFollow(items.find((i) => i.state === "uploading")?.id, batch);
	return (
		<ListScrollArea
			viewportLabel={t("Files")}
			viewportRef={viewport}
			// About one and a half rows; under that the card itself scrolls.
			className="min-h-24 border-border border-y"
		>
			<ol className="divide-y divide-border [&>li]:pe-3">{items.map((i) => i.row)}</ol>
		</ListScrollArea>
	);
}

/** The chat box's list. Chat hosts rule out scrolling inside a card, so a long
 *  list shows the rows that matter now and a button for the rest; a count
 *  instead when the host's `maxHeight` has no room for them. */
function ShortList({ items, maxHeight }: { items: ListItem[]; maxHeight?: number }) {
	const { tn } = useT();
	const touch = useTouch();
	const [all, setAll] = useState(false);
	const room =
		maxHeight === undefined
			? items.length
			: Math.max(1, Math.floor((maxHeight - CHAT_REST_PX) / CHAT_ROW_PX));
	const canExpand = room >= items.length;
	const picked = new Set(
		[...items]
			.sort((a, b) => PRIORITY[a.state] - PRIORITY[b.state] || a.id - b.id)
			.slice(0, all && canExpand ? items.length : Math.min(ROWS_IN_CHAT, room))
			.map((i) => i.id),
	);
	const hidden = items.length - picked.size;
	const rest = tn({ one: "{count} more file", other: "{count} more files" }, hidden);
	return (
		<>
			<ol className="divide-y divide-border">
				{items.filter((i) => picked.has(i.id)).map((i) => i.row)}
			</ol>
			{hidden > 0 && !canExpand ? (
				<p className="text-center text-muted-foreground">{rest}</p>
			) : hidden > 0 ? (
				<Button
					type="button"
					variant="ghost"
					size={touch ? "lg" : "sm"}
					onClick={() => setAll(true)}
				>
					{rest}
				</Button>
			) : null}
		</>
	);
}

export { ScrollingList, ShortList };
