import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { untilFolderRenameAccepted } from "./folder-renames";

const reply = (status: number, body: unknown) => () =>
	Promise.resolve(new Response(JSON.stringify(body), { status }));
const refused = reply(503, { error: "folder_unavailable" });

describe("untilFolderRenameAccepted", () => {
	beforeEach(() => {
		vi.useFakeTimers();
	});
	afterEach(() => {
		vi.useRealTimers();
	});

	it("keeps asking while the server refuses, and returns once a rename lands", async () => {
		const rename = vi
			.fn(reply(200, { renamed: true }))
			.mockImplementationOnce(refused)
			.mockImplementationOnce(refused);
		const done = untilFolderRenameAccepted(rename);
		await vi.runAllTimersAsync();
		await done;
		expect(rename).toHaveBeenCalledTimes(3);
	});

	it("throws at once on any other failure", async () => {
		const rename = vi.fn(reply(500, { error: "boom" }));
		await expect(untilFolderRenameAccepted(rename)).rejects.toThrow(/500.*boom/u);
		expect(rename).toHaveBeenCalledTimes(1);
	});

	it("does not take a different 503 for the startup refusal", async () => {
		const rename = reply(503, { error: "db_down" });
		await expect(untilFolderRenameAccepted(rename)).rejects.toThrow(/503.*db_down/u);
	});

	it("names the refusal when the server never becomes ready", async () => {
		const done = expect(untilFolderRenameAccepted(refused, 5000)).rejects.toThrow(/still refused/u);
		await vi.runAllTimersAsync();
		await done;
	});
});
