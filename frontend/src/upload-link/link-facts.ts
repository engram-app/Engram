/** The time alone when it is today, else with the date. */
function linkExpiry(iso: string, locale?: string): string {
	const at = new Date(iso);
	const today = at.toDateString() === new Date().toDateString();
	return new Intl.DateTimeFormat(locale, {
		...(today ? {} : { month: "short", day: "numeric" }),
		hour: "numeric",
		minute: "2-digit",
	}).format(at);
}

/** A redeemed session ends after this long without a request (the server's
 *  `UploadLinks.session_idle_seconds`). */
const IDLE_MINUTES = 30;

const FEW_FILES = 5;
const LOW_BYTES = 0.2;

/** Close enough to the link's limits to be worth showing what is left. */
function nearLimit(filesLeft: number, bytesLeft: number, maxBytes: number): boolean {
	return filesLeft <= FEW_FILES || bytesLeft < maxBytes * LOW_BYTES;
}

export { IDLE_MINUTES, linkExpiry, nearLimit };
