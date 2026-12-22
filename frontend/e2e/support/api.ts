import { expect, type Page } from "@playwright/test";

export const PASS = "E2eTestPass!99";

// First-run admin claim token, pinned on the backend via ENGRAM_SETUP_TOKEN
// (verify.yml). Sent on every register: any of them may be the first signup.
export const SETUP_TOKEN = process.env.ENGRAM_SETUP_TOKEN ?? "e2e-setup-token";

export async function registerAndLogin(baseURL: string, email: string): Promise<string> {
	const reg = await fetch(`${baseURL}/api/auth/register`, {
		method: "POST",
		headers: { "Content-Type": "application/json" },
		body: JSON.stringify({ email, password: PASS, setup_token: SETUP_TOKEN }),
	});
	if (!reg.ok && reg.status !== 422) {
		throw new Error(`register failed: ${reg.status} ${await reg.text()}`);
	}

	const login = await fetch(`${baseURL}/api/auth/login`, {
		method: "POST",
		headers: { "Content-Type": "application/json" },
		body: JSON.stringify({ email, password: PASS }),
	});
	if (!login.ok) {
		throw new Error(`login failed: ${login.status} ${await login.text()}`);
	}
	const { access_token } = (await login.json()) as { access_token: string };

	const auth = { "Content-Type": "application/json", Authorization: `Bearer ${access_token}` };
	const prof = await fetch(`${baseURL}/api/onboarding/profile`, {
		method: "PATCH",
		headers: auth,
		body: JSON.stringify({ uses_obsidian: true, tools: ["claude"] }),
	});
	if (!prof.ok) {
		throw new Error(`onboarding PATCH failed: ${prof.status} ${await prof.text()}`);
	}

	return access_token;
}

export async function createVault(
	baseURL: string,
	token: string,
	name: string,
): Promise<{ id: string; name: string; slug: string }> {
	const res = await fetch(`${baseURL}/api/vaults/register`, {
		method: "POST",
		headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
		body: JSON.stringify({ name, client_id: crypto.randomUUID() }),
	});
	if (!res.ok) {
		throw new Error(`vault create failed: ${res.status} ${await res.text()}`);
	}
	// /vaults/register answers with the vault flat, not wrapped in { vault }.
	return (await res.json()) as { id: string; name: string; slug: string };
}

export async function upsertNote(
	baseURL: string,
	token: string,
	vaultId: string,
	path: string,
	content: string,
	version?: number,
): Promise<{ id: string }> {
	const res = await fetch(`${baseURL}/api/notes`, {
		method: "POST",
		headers: {
			"Content-Type": "application/json",
			Authorization: `Bearer ${token}`,
			"X-Vault-Id": String(vaultId),
		},
		body: JSON.stringify({ path, content, mtime: Date.now() / 1000, version }),
	});
	if (!res.ok) {
		throw new Error(`note upsert failed: ${res.status} ${await res.text()}`);
	}
	const { note } = (await res.json()) as { note: { id: string } };
	return { id: note.id };
}

export async function createFolder(
	baseURL: string,
	token: string,
	vaultId: string,
	folder: string,
): Promise<void> {
	const res = await fetch(`${baseURL}/api/folders`, {
		method: "POST",
		headers: {
			"Content-Type": "application/json",
			Authorization: `Bearer ${token}`,
			"X-Vault-Id": String(vaultId),
		},
		body: JSON.stringify({ folder }),
	});
	if (!res.ok) {
		throw new Error(`folder create failed: ${res.status} ${await res.text()}`);
	}
}

// Returns the raw response: a refusal (503 on a fresh database) is an answer
// the caller handles, not a setup failure.
export function renameFolder(
	baseURL: string,
	token: string,
	vaultId: string,
	oldPath: string,
	newPath: string,
): Promise<Response> {
	return fetch(`${baseURL}/api/folders/rename`, {
		method: "POST",
		headers: {
			"Content-Type": "application/json",
			Authorization: `Bearer ${token}`,
			"X-Vault-Id": String(vaultId),
		},
		body: JSON.stringify({ old_path: oldPath, new_path: newPath }),
	});
}

// Matches "the browser is on this note's page". Notes are served at
// /v/:vaultSlug/:noteId and specs do not know the slug, so the slug segment
// stays a wildcard -- but the /v/ prefix is pinned deliberately.
//
// This used to anchor only on the trailing id, which made the whole Playwright
// suite blind to the URL shape: it matched /work/7 and /v/work/7 identically,
// so a half-migrated frontend would have shipped green. Pinning the prefix is
// the only assertion at ANY layer that runs against real Phoenix and proves
// the deployed URL shape.
export function noteUrlRe(noteId: string | string): RegExp {
	return new RegExp(`/v/[^/]+/${noteId}(?:[?#]|$)`, "u");
}

// For `not.toHaveURL` assertions ("we navigated AWAY from the dead note").
// noteUrlRe must NOT be used there: tightening it to pin /v/ made every
// negative assertion EASIER to satisfy, so a regression stranding the browser
// on the legacy /note/<id> shape -- which noteHref(undefined, id) still
// emits -- would pass green. This stays loose on purpose.
export function anyNoteUrlRe(noteId: string | string): RegExp {
	return new RegExp(`/${noteId}(?:[?#]|$)`, "u");
}

// Signs in through the local-auth form and waits until the page has left
// /sign-in. Callers assert where they expect to land.
export async function signIn(page: Page, email: string, password = PASS): Promise<void> {
	await page.goto("/sign-in/");
	await page.getByLabel("Email").fill(email);
	await page.getByLabel("Password", { exact: true }).fill(password);
	await page.getByRole("button", { name: /sign in/iu }).click();
	await expect(page).not.toHaveURL(/\/sign-in/u, { timeout: 15_000 });
}

// "/" is a transient URL: VaultRedirect replaces it with /v/:slug once the vault
// list loads. Asserting toHaveURL("/") races that redirect (passes only if seen
// before it). Wait for the settled vault home instead; bounded by expect.timeout.
export async function expectVaultHome(page: Page): Promise<void> {
	await expect(page).toHaveURL(/\/v\/[^/]+/u);
}

// Navigates straight to the legacy /note/:id, which the AuthGuard redirects to
// /sign-in. Seeds localStorage["engram.activeVaultId"] on the sign-in page
// BEFORE completing sign-in, not after, so the value survives the
// post-sign-in redirect and NotePage's first query targets the right vault.
// The vault-switcher's auto-select would not pick the newly created vault in
// time otherwise. Then signs in and asserts arrival on the note — via the
// legacy-note redirect, which lands on /:vaultSlug/:noteId.
export async function signInForNote(
	page: Page,
	email: string,
	vaultId: string,
	noteId: string,
): Promise<void> {
	await page.goto(`/note/${noteId}`);
	await expect(page).toHaveURL(/\/sign-in/u, { timeout: 10_000 });

	await page.evaluate((id) => {
		localStorage.setItem("engram.activeVaultId", String(id));
	}, vaultId);

	await page.getByLabel("Email").fill(email);
	await page.getByLabel("Password", { exact: true }).fill(PASS);
	await page.getByRole("button", { name: /sign in/iu }).click();

	await expect(page).toHaveURL(noteUrlRe(noteId), { timeout: 10_000 });
}

/**
 * Delete a throwaway user and everything it owns (DELETE /api/me cascades). The
 * DB-agnostic cleanup: db-cleanup.ts only reaches a localhost DATABASE_URL and its
 * single DELETE aborts on notes' FK, so specs that create vaults delete their own
 * user instead. Never throws; a refusal (e.g. the instance's only admin) is
 * logged so a stranded user is visible.
 */
export async function deleteAccount(
	baseURL: string,
	email: string,
	password = PASS,
): Promise<void> {
	try {
		const login = await fetch(`${baseURL}/api/auth/login`, {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ email, password }),
		});
		if (!login.ok) {
			console.warn(`deleteAccount: login ${email} failed: ${login.status}`);
			return;
		}
		const { access_token } = (await login.json()) as { access_token: string };
		const res = await fetch(`${baseURL}/api/me`, {
			method: "DELETE",
			headers: { "Content-Type": "application/json", Authorization: `Bearer ${access_token}` },
			body: JSON.stringify({ password }),
		});
		if (!res.ok) {
			console.warn(
				`deleteAccount: DELETE /api/me ${email} failed: ${res.status} ${await res.text()}`,
			);
		}
	} catch (err) {
		console.warn(`deleteAccount: ${email} errored: ${String(err)}`);
	}
}
