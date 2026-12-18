import { render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { resetRedeem } from "./redeem";
import UploadPage from "./upload-page";

const session = {
	session_token: "eul_x",
	vault: { id: "v1", name: "Notes" },
	owner_hint: "t***@example.com",
	folder: "inbox",
	max_files: 5,
	max_bytes: 1000,
	used_files: 0,
	used_bytes: 0,
	formats: [2],
	part_size: 8_388_608,
	session_expires_at: "2026-12-18T20:00:00Z",
};

beforeEach(() => {
	resetRedeem();
	window.history.replaceState(null, "", "/upload#linktoken123");
});
afterEach(() => {
	vi.unstubAllGlobals();
});

describe("UploadPage redeem", () => {
	it("clears the hash before the first network call and sends the token in the body", async () => {
		let hashAtFetch: string | null = null;
		const fetchMock = vi.fn(async (_url: string, init: RequestInit) => {
			hashAtFetch = window.location.hash;
			expect(JSON.parse(String(init.body))).toEqual({ token: "linktoken123" });
			expect(new Headers(init.headers).has("authorization")).toBe(false);
			return new Response(JSON.stringify(session), { status: 200 });
		});
		vi.stubGlobal("fetch", fetchMock);
		render(<UploadPage />);
		await screen.findByRole("heading", { name: /Uploading to Notes \/ inbox/u });
		expect(hashAtFetch).toBe("");
		expect(fetchMock).toHaveBeenCalledTimes(1);
		expect(screen.getByRole("heading").textContent).toContain("t***@example.com");
	});

	it("shows the re-ask message on 410", async () => {
		vi.stubGlobal(
			"fetch",
			vi.fn(async () => new Response('{"error":"link_unavailable"}', { status: 410 })),
		);
		render(<UploadPage />);
		await waitFor(() =>
			expect(screen.getByRole("alert").textContent).toBe(
				"This link was already used or has expired. Ask the assistant for a new one.",
			),
		);
	});
});
