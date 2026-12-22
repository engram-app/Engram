import { describe, expect, it, vi } from "vitest";
import type { UploadOpts, UploadResult } from "../api/attachment-transfer";
import { ApiError } from "../api/client";
import { suffixedName } from "./names";
import { uploadIntoFolder } from "./upload-file";

const exists = () => new ApiError(409, "exists", undefined, "exists");
const file = new File(["x"], "report.final.pdf");

describe("suffixedName", () => {
	it("puts the counter before the last extension", () => {
		expect(suffixedName("report.final.pdf", 1)).toBe("report.final (1).pdf");
	});
	it("handles names without an extension and dotfiles", () => {
		expect(suffixedName("README", 2)).toBe("README (2)");
		expect(suffixedName(".env", 3)).toBe(".env (3)");
	});
});

describe("uploadIntoFolder", () => {
	it("retries `exists` with name (1).ext, name (2).ext", async () => {
		const upload = vi
			.fn()
			.mockRejectedValueOnce(exists())
			.mockRejectedValueOnce(exists())
			.mockResolvedValueOnce({ attachment: null });
		const res = await uploadIntoFolder(file, "inbox", {}, upload);
		expect(res.name).toBe("report.final (2).pdf");
		expect(upload.mock.calls.map((c) => c[1])).toEqual([
			"inbox/report.final.pdf",
			"inbox/report.final (1).pdf",
			"inbox/report.final (2).pdf",
		]);
	});

	it("gives up after five suffixes and throws the conflict", async () => {
		const upload = vi.fn().mockRejectedValue(exists());
		await expect(uploadIntoFolder(file, "", {}, upload)).rejects.toMatchObject({ status: 409 });
		expect(upload).toHaveBeenCalledTimes(6);
		expect(upload.mock.calls[5]?.[1]).toBe("report.final (5).pdf");
	});

	/** An upload whose connection drops while the server saves it. */
	const droppedAtSave = (check: () => Promise<unknown>) =>
		vi.fn(async (_file: File, _path: string, opts?: UploadOpts) => {
			opts?.onCompleting?.(check as () => Promise<UploadResult | null>);
			throw new TypeError("Failed to fetch");
		});

	it("a file saved before the connection dropped is not saved again", async () => {
		const f = new File(["x"], "a.pdf");
		const check = vi
			.fn()
			.mockRejectedValueOnce(new TypeError("Failed to fetch"))
			.mockResolvedValueOnce({ attachment: null });
		const upload = droppedAtSave(check);
		await expect(uploadIntoFolder(f, "in", {}, upload)).rejects.toBeInstanceOf(TypeError);
		await expect(uploadIntoFolder(f, "in", {}, upload)).rejects.toBeInstanceOf(TypeError);
		await expect(uploadIntoFolder(f, "in", {}, upload)).resolves.toEqual({ name: "a.pdf" });
		expect(upload).toHaveBeenCalledTimes(1);
	});

	it("a file the server did not save is sent again under its own name", async () => {
		const f = new File(["x"], "a.pdf");
		await expect(
			uploadIntoFolder(
				f,
				"in",
				{},
				droppedAtSave(() => Promise.resolve(null)),
			),
		).rejects.toBeInstanceOf(TypeError);
		const again = vi.fn().mockResolvedValue({ attachment: null });
		await expect(uploadIntoFolder(f, "in", {}, again)).resolves.toEqual({ name: "a.pdf" });
		expect(again).toHaveBeenCalledTimes(1);
	});

	it("does not retry other errors", async () => {
		const upload = vi.fn().mockRejectedValue(new ApiError(500, "boom"));
		await expect(uploadIntoFolder(file, "a", {}, upload)).rejects.toMatchObject({ status: 500 });
		expect(upload).toHaveBeenCalledTimes(1);
	});
});
