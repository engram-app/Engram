import { describe, expect, it, vi } from "vitest";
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

	it("does not retry other errors", async () => {
		const upload = vi.fn().mockRejectedValue(new ApiError(500, "boom"));
		await expect(uploadIntoFolder(file, "a", {}, upload)).rejects.toMatchObject({ status: 500 });
		expect(upload).toHaveBeenCalledTimes(1);
	});
});
