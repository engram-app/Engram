import { render, screen, waitFor } from "@testing-library/react";
import { beforeAll, expect, it, vi } from "vitest";
import { ApiError, api } from "../api/client";
import AttachmentImg from "./attachment-img";

beforeAll(() => {
	// jsdom lacks createObjectURL/revokeObjectURL
	URL.createObjectURL = vi.fn(() => "blob:fake");
	URL.revokeObjectURL = vi.fn();
});

it("fetches the attachment with ?raw=1 and renders an img", async () => {
	const spy = vi
		.spyOn(api, "getBlob")
		.mockResolvedValueOnce(new Blob(["x"], { type: "image/png" }));
	render(<AttachmentImg path="img/a.png" alt="A" />);
	await waitFor(() => expect(screen.getByRole("img")).toBeInTheDocument());
	expect(spy).toHaveBeenCalledWith(
		"/attachments/img/a.png?raw=1",
		expect.objectContaining({ signal: expect.any(AbortSignal) }),
	);
});

it('says "Missing attachment" only on a real 404', async () => {
	vi.spyOn(api, "getBlob").mockRejectedValueOnce(new ApiError(404, "not found"));
	render(<AttachmentImg path="img/a.png" />);
	await waitFor(() => expect(screen.getByText(/missing attachment/iu)).toBeInTheDocument());
});

it('does NOT claim "missing" on a transient 5xx — says temporarily unavailable', async () => {
	vi.spyOn(api, "getBlob").mockRejectedValueOnce(new ApiError(502, "storage down"));
	render(<AttachmentImg path="img/a.png" />);
	await waitFor(() => expect(screen.getByText(/temporarily unavailable/iu)).toBeInTheDocument());
	expect(screen.queryByText(/missing attachment/iu)).not.toBeInTheDocument();
});

it("stops retrying a verify_pending fetch once unmounted", async () => {
	vi.useFakeTimers();
	try {
		const spy = vi
			.spyOn(api, "getBlob")
			.mockRejectedValue(new ApiError(503, "being verified", 1, "verify_pending"));
		spy.mockClear();
		const { unmount } = render(<AttachmentImg path="img/fresh.png" />);
		await vi.advanceTimersByTimeAsync(10);
		expect(spy).toHaveBeenCalledTimes(1);
		unmount();
		await vi.advanceTimersByTimeAsync(60_000);
		expect(spy).toHaveBeenCalledTimes(1);
		expect(vi.getTimerCount()).toBe(0);
	} finally {
		vi.useRealTimers();
	}
});
