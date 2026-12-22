const POLL_MS = 1000;

/**
 * Repeat `rename` (a real rename of a folder holding a note) until the server
 * accepts it.
 *
 * A fresh database refuses such a rename (503 `folder_unavailable`) until the
 * `note_name` data migration has closed its ledger, about a minute after boot.
 * The suite runs two servers on one database without clustering them, so when
 * the other server closes it, this one can keep its cached "not done" for up
 * to 60 s more (Engram#3012). The app shows the new name optimistically and
 * then rolls it back, which read as "the second tab missed the rename".
 *
 * Any other failure throws at once. No Playwright import here: the unit test
 * runs under vitest.
 */
export async function untilFolderRenameAccepted(
	rename: () => Promise<Response>,
	budgetMs = 180_000,
): Promise<void> {
	const deadline = Date.now() + budgetMs;
	while (true) {
		const res = await rename();
		if (res.ok) {
			return;
		}
		const body = await res.text();
		if (res.status !== 503 || !body.includes("folder_unavailable")) {
			throw new Error(`folder rename probe failed: ${res.status} ${body}`);
		}
		if (Date.now() + POLL_MS > deadline) {
			throw new Error(`folder renames still refused after ${budgetMs}ms: ${res.status} ${body}`);
		}
		await new Promise((resolve) => setTimeout(resolve, POLL_MS));
	}
}
