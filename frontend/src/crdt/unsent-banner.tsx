import { useEffect, useState, useSyncExternalStore } from "react";
import { useT } from "@/i18n/locale-provider";
import { heldCount, subscribeToHeldOps } from "./held-ops";

/** A change that goes out at once is not worth a message. */
const SHOW_AFTER_MS = 5000;

/** Says that changes made here have not reached the server. */
export function UnsentBanner() {
	const { tn } = useT();
	const count = useSyncExternalStore(subscribeToHeldOps, heldCount);
	const waiting = count > 0;
	const [show, setShow] = useState(false);
	useEffect(() => {
		if (!waiting) {
			return;
		}
		const timer = setTimeout(() => setShow(true), SHOW_AFTER_MS);
		return () => {
			clearTimeout(timer);
			setShow(false);
		};
	}, [waiting]);

	if (!(waiting && show)) {
		return null;
	}
	return (
		<aside role="status" className="bg-muted px-4 py-2 text-center text-muted-foreground text-sm">
			{tn(
				{
					one: "{count} change is not sent yet. It is saved in this browser.",
					other: "{count} changes are not sent yet. They are saved in this browser.",
				},
				count,
			)}
		</aside>
	);
}
