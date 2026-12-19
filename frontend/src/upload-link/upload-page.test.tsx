import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { resetRedeem } from "./redeem";
import { uploadIntoFolder } from "./upload-file";
import UploadPage from "./upload-page";
import { Uploader } from "./uploader";

vi.mock("./upload-file", async (orig) => ({
	...(await orig<typeof import("./upload-file")>()),
	uploadIntoFolder: vi.fn(async (file: File) => ({ name: file.name })),
}));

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

describe("Uploader picker", () => {
	const input = () => screen.getByLabelText("Drop files here or choose files") as HTMLInputElement;
	const pick = (...names: string[]) =>
		fireEvent.change(input(), { target: { files: names.map((n) => new File(["hi"], n)) } });
	const listed = () =>
		Array.from(document.querySelectorAll("ol > li"), (li) => li.textContent?.replace(/\d+$/u, ""));

	it("a normal multi-select stays multiple and shows no hint", async () => {
		render(<Uploader session={session} />);
		const picker = input();
		expect(picker.multiple).toBe(true);
		pick("a.txt", "b.txt");
		await waitFor(() => expect(listed()).toHaveLength(2));
		expect(picker.multiple).toBe(true);
		expect(screen.queryByText(/one at a time/u)).toBeNull();
	});

	it("an empty FileList switches to single-file mode with a hint", () => {
		render(<Uploader session={session} />);
		fireEvent.change(input(), { target: { files: [] } });
		expect(input().multiple).toBe(false);
		expect(screen.getByText(/one at a time/u)).toBeTruthy();
	});

	it("files added one at a time accumulate", async () => {
		render(<Uploader session={session} />);
		fireEvent.change(input(), { target: { files: [] } });
		pick("a.txt");
		await waitFor(() => expect(listed()).toEqual(["a.txt"]));
		pick("b.txt");
		await waitFor(() => expect(listed()).toEqual(["a.txt", "b.txt"]));
		expect(input().multiple).toBe(false);
	});

	it("keeps the link's file cap in single mode", async () => {
		render(<Uploader session={{ ...session, max_files: 1 }} />);
		fireEvent.change(input(), { target: { files: [] } });
		pick("a.txt");
		await waitFor(() => expect(listed()).toHaveLength(1));
		pick("b.txt");
		await waitFor(() =>
			expect(screen.getAllByRole("alert")[0]?.textContent).toMatch(/over this link/u),
		);
		expect(listed()).toEqual(["a.txt"]);
	});

	it("keeps the link's byte cap in single mode", async () => {
		render(<Uploader session={{ ...session, max_bytes: 3 }} />);
		fireEvent.change(input(), { target: { files: [] } });
		pick("a.txt");
		await waitFor(() => expect(listed()).toHaveLength(1));
		pick("b.txt");
		await waitFor(() =>
			expect(screen.getAllByRole("alert")[0]?.textContent).toMatch(/over this link/u),
		);
		expect(listed()).toEqual(["a.txt"]);
	});

	it("picking the same file again does not upload a second copy", async () => {
		vi.mocked(uploadIntoFolder).mockClear();
		render(<Uploader session={session} />);
		fireEvent.change(input(), { target: { files: [] } });
		const a = new File(["hi"], "a.txt", { lastModified: 1 });
		fireEvent.change(input(), { target: { files: [a] } });
		await waitFor(() => expect(listed()).toEqual(["a.txt"]));
		await waitFor(() => expect(input().disabled).toBe(false));
		fireEvent.change(input(), {
			target: { files: [new File(["hi"], "a.txt", { lastModified: 1 })] },
		});
		await waitFor(() => expect(input().disabled).toBe(false));
		expect(listed()).toEqual(["a.txt"]);
		expect(uploadIntoFolder).toHaveBeenCalledTimes(1);
	});
});
