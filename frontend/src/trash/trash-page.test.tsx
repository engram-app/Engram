import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { ApiError, api, LimitExceededError } from "@/api/client";
import { notify } from "@/lib/notify";
import TrashPage from "./trash-page";

vi.mock("@/lib/notify", () => ({ notify: { success: vi.fn(), error: vi.fn() } }));

const hours = (n: number) => new Date(Date.now() + n * 3_600_000).toISOString();

const NOTE = {
	id: "n1",
	kind: "note",
	path: "Projects/Alpha/Plan.md",
	readable: true,
	deleted_at: hours(-24),
	expires_at: hours(27 * 24 - 1),
};
const FILE = {
	id: "a1",
	kind: "attachment",
	path: "photo.png",
	readable: true,
	deleted_at: hours(-2),
	expires_at: hours(22),
};
const DAMAGED = { ...NOTE, id: "n2", path: null, readable: false };

const page = (items: object[], next_cursor: string | null = null, emptying = false) => ({
	items,
	next_cursor,
	retention_days: 28,
	emptying,
	empty_failed: false,
});

const get = vi.spyOn(api, "get");
const post = vi.spyOn(api, "post");
const del = vi.spyOn(api, "del");

function renderPage() {
	const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
	render(
		<QueryClientProvider client={client}>
			<TrashPage />
		</QueryClientProvider>,
	);
	return client;
}

const row = async (name: string) => {
	const found = (await screen.findByRole("heading", { name })).closest("li");
	if (!found) {
		throw new Error(`no row for ${name}`);
	}
	return within(found);
};

describe("Trash page", () => {
	beforeEach(() => {
		vi.clearAllMocks();
		get.mockResolvedValue(page([NOTE, FILE]));
	});

	it("shows each item's name, old folder and the time it has left", async () => {
		renderPage();
		const note = await row("Plan");
		expect(note.getByText("Projects/Alpha")).toBeInTheDocument();
		expect(note.getByText("27 days left")).toBeInTheDocument();
		const file = await row("photo.png");
		expect(file.getByText("Vault root")).toBeInTheDocument();
		expect(file.getByText("Less than 1 day left")).toBeInTheDocument();
		// The server's number, not one of ours.
		expect(screen.getByText(/stay here for 28 days/u)).toBeInTheDocument();
	});

	it("restores an item, drops its row and keeps the keyboard's place", async () => {
		post.mockResolvedValue({ path: NOTE.path });
		renderPage();
		fireEvent.click(await screen.findByRole("button", { name: "Restore Plan" }));
		await waitFor(() => expect(screen.queryByText("Plan")).toBeNull());
		expect(post).toHaveBeenCalledWith("/trash/note/n1/restore");
		expect(notify.success).toHaveBeenCalledWith("Restored Plan");
		expect(screen.getByText("photo.png")).toBeInTheDocument();
		expect(screen.getByRole("heading", { name: "Trash" })).toHaveFocus();
	});

	it("says why a restore was refused and keeps the row", async () => {
		post.mockRejectedValue(new ApiError(409, "path_taken"));
		renderPage();
		fireEvent.click(await screen.findByRole("button", { name: "Restore Plan" }));
		await waitFor(() =>
			expect(notify.error).toHaveBeenCalledWith("Couldn't restore Plan", {
				description: expect.stringContaining("already") as string,
			}),
		);
		expect(screen.getByText("Plan")).toBeInTheDocument();
	});

	it("leaves a plan limit to the upgrade dialog", async () => {
		// What the api client throws for a 402: not an ApiError.
		post.mockRejectedValue(new LimitExceededError("notes_cap_exceeded", "notes_cap", 1, 1, null));
		renderPage();
		const button = await screen.findByRole("button", { name: "Restore Plan" });
		fireEvent.click(button);
		await waitFor(() => expect(post).toHaveBeenCalled());
		await waitFor(() => expect(button).toBeEnabled());
		expect(notify.error).not.toHaveBeenCalled();
	});

	it("lists a damaged item without a restore, beside the others", async () => {
		get.mockResolvedValue(page([DAMAGED, NOTE]));
		renderPage();
		const damaged = await row("Unreadable note");
		expect(damaged.queryByRole("button", { name: /Restore/u })).toBeNull();
		expect(screen.getByRole("button", { name: "Restore Plan" })).toBeEnabled();
	});

	it("loads the next page on demand", async () => {
		get.mockResolvedValueOnce(page([NOTE], "c+1")).mockResolvedValueOnce(page([FILE]));
		renderPage();
		fireEvent.click(await screen.findByRole("button", { name: "Show more" }));
		expect(await screen.findByText("photo.png")).toBeInTheDocument();
		expect(get).toHaveBeenLastCalledWith("/trash?cursor=c%2B1");
		expect(screen.queryByRole("button", { name: "Show more" })).toBeNull();
	});

	it("says when the trash is empty", async () => {
		get.mockResolvedValue(page([]));
		renderPage();
		expect(await screen.findByText("There are no deleted items.")).toBeInTheDocument();
	});

	it("offers a retry when the list cannot be loaded", async () => {
		get.mockRejectedValueOnce(new Error("down"));
		renderPage();
		expect(await screen.findByRole("alert")).toHaveTextContent("Couldn't load the deleted items.");
		fireEvent.click(screen.getByRole("button", { name: "Try again" }));
		expect(await screen.findByText("Plan")).toBeInTheDocument();
	});

	it("retries the re-read that failed, not the next page", async () => {
		get.mockResolvedValue(page([NOTE], "c1"));
		const client = renderPage();
		await row("Plan");
		get.mockRejectedValueOnce(new Error("down")).mockResolvedValue(page([FILE, NOTE], "c1"));
		await client.invalidateQueries({ queryKey: ["trash"] });
		get.mockClear();
		fireEvent.click(await screen.findByRole("button", { name: "Try again" }));
		expect(await screen.findByText("photo.png")).toBeInTheDocument();
		expect(get.mock.calls).toEqual([["/trash"]]);
	});

	it("retries the next page when that is what failed", async () => {
		get.mockResolvedValueOnce(page([NOTE], "c1")).mockRejectedValueOnce(new Error("down"));
		renderPage();
		fireEvent.click(await screen.findByRole("button", { name: "Show more" }));
		get.mockClear();
		get.mockResolvedValue(page([FILE]));
		fireEvent.click(await screen.findByRole("button", { name: "Try again" }));
		expect(await screen.findByText("photo.png")).toBeInTheDocument();
		expect(get.mock.calls).toEqual([["/trash?cursor=c1"]]);
	});

	const confirm = async (name: string) =>
		fireEvent.click(within(await screen.findByRole("dialog")).getByRole("button", { name }));

	it("erases an item only after the confirm, which names it and the backups", async () => {
		del.mockResolvedValue(undefined);
		renderPage();
		fireEvent.click(await screen.findByRole("button", { name: "Delete Plan forever" }));
		const dialog = await screen.findByRole("dialog", { name: "Delete Plan forever?" });
		expect(dialog).toHaveTextContent("can't restore it");
		expect(dialog).toHaveTextContent("up to 90 days");
		expect(del).not.toHaveBeenCalled();

		await confirm("Delete forever");
		await waitFor(() => expect(screen.queryByText("Plan")).toBeNull());
		expect(del).toHaveBeenCalledWith("/trash/note/n1");
		expect(notify.success).toHaveBeenCalledWith("Deleted Plan forever");
		expect(screen.getByText("photo.png")).toBeInTheDocument();
		await waitFor(() => expect(screen.getByRole("heading", { name: "Trash" })).toHaveFocus());
	});

	it("erases nothing on Cancel", async () => {
		renderPage();
		fireEvent.click(await screen.findByRole("button", { name: "Delete Plan forever" }));
		await confirm("Cancel");
		await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
		fireEvent.click(screen.getByRole("button", { name: "Empty trash" }));
		await confirm("Cancel");
		expect(del).not.toHaveBeenCalled();
		expect(post).not.toHaveBeenCalled();
	});

	it("keeps the row and says so when the erase failed", async () => {
		del.mockRejectedValue(new ApiError(503, "not_erased"));
		renderPage();
		fireEvent.click(await screen.findByRole("button", { name: "Delete Plan forever" }));
		await confirm("Delete forever");
		await waitFor(() =>
			expect(notify.error).toHaveBeenCalledWith("Couldn't delete Plan", {
				description: expect.stringContaining("still in the trash") as string,
			}),
		);
		expect(notify.success).not.toHaveBeenCalled();
		expect(screen.getByText("Plan")).toBeInTheDocument();
	});

	it("can erase an item whose name cannot be read", async () => {
		del.mockResolvedValue(undefined);
		get.mockResolvedValue(page([DAMAGED]));
		renderPage();
		const damaged = await row("Unreadable note");
		fireEvent.click(damaged.getByRole("button", { name: "Delete Unreadable note forever" }));
		await confirm("Delete forever");
		await waitFor(() => expect(del).toHaveBeenCalledWith("/trash/note/n2"));
	});

	describe("Empty trash", () => {
		beforeEach(() => {
			post.mockResolvedValue({ before: new Date().toISOString() });
		});

		const press = async () => {
			fireEvent.click(await screen.findByRole("button", { name: "Empty trash" }));
			await screen.findByRole("dialog", { name: "Empty the trash?" });
			await confirm("Empty trash");
		};

		it("follows the server until it is done, then says so", async () => {
			renderPage();
			await row("Plan");
			get.mockResolvedValue(page([NOTE], null, true));
			await press();
			expect(post).toHaveBeenCalledWith("/trash/empty");
			expect(await screen.findByText(/^Emptying the trash/u)).toBeInTheDocument();
			expect(screen.getByRole("button", { name: "Empty trash" })).toBeDisabled();
			expect(notify.success).not.toHaveBeenCalled();

			get.mockResolvedValue(page([]));
			// The real poll, so this waits for it.
			await waitFor(() => expect(notify.success).toHaveBeenCalledWith("Emptied the trash"), {
				timeout: 6000,
			});
			expect(screen.getByText("There are no deleted items.")).toBeInTheDocument();
			expect(screen.queryByText(/^Emptying the trash/u)).toBeNull();
			expect(notify.error).not.toHaveBeenCalled();
		}, 15_000);

		it("counts an item deleted after the press as kept, not as a failure", async () => {
			renderPage();
			await row("Plan");
			get.mockResolvedValue(page([{ ...NOTE, id: "n9", deleted_at: hours(1) }]));
			await press();
			await waitFor(() => expect(notify.success).toHaveBeenCalledWith("Emptied the trash"));
		});

		it("never reports success while items it should have erased remain", async () => {
			renderPage();
			await row("Plan");
			get.mockResolvedValue(page([FILE]));
			await press();
			await waitFor(() =>
				expect(notify.error).toHaveBeenCalledWith("Couldn't empty the trash", {
					description: expect.stringContaining("still in it") as string,
				}),
			);
			expect(notify.success).not.toHaveBeenCalled();
		});

		// A file the server started to erase is not listed while it is unsettled.
		it("never reports success when the server gave up, though nothing is listed", async () => {
			renderPage();
			await row("Plan");
			get.mockResolvedValue({ ...page([]), empty_failed: true });
			await press();
			await waitFor(() =>
				expect(notify.error).toHaveBeenCalledWith("Couldn't empty the trash", {
					description: expect.stringContaining("still in it") as string,
				}),
			);
			expect(notify.success).not.toHaveBeenCalled();
		});

		it("says when it could not start", async () => {
			post.mockRejectedValue(new Error("down"));
			renderPage();
			await press();
			await waitFor(() => expect(notify.error).toHaveBeenCalled());
			expect(screen.getByText("Plan")).toBeInTheDocument();
		});
	});

	it("has nothing to empty when the trash is empty", async () => {
		get.mockResolvedValue(page([]));
		renderPage();
		await screen.findByText("There are no deleted items.");
		expect(screen.queryByRole("button", { name: "Empty trash" })).toBeNull();
	});
});
