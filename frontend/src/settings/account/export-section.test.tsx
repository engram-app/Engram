import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { toast } from "sonner";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { AccountExport, AccountExports } from "@/api/account-exports";
import { Dialog, DialogContent, DialogTitle } from "@/components/ui/dialog";
import { ExportOffer, ExportSection } from "./export-section";

const { api, saveBlob } = vi.hoisted(() => ({
	api: { get: vi.fn(), post: vi.fn(), getBlob: vi.fn() },
	saveBlob: vi.fn(),
}));
vi.mock("@/api/client", async (original) => ({ ...(await original<object>()), api }));
const { config, billing } = vi.hoisted(() => ({
	config: { billingEnabled: true },
	billing: { data: { tier: "pro" } },
}));
vi.mock("@/config-context", () => ({ useConfig: () => config }));
vi.mock("@/api/queries", () => ({ useBillingStatus: () => billing }));
vi.mock("@/lib/save-blob", () => ({ saveBlob, saveUrl: vi.fn() }));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

const READY: AccountExport = {
	id: "e1",
	status: "ready",
	requested_at: "2026-12-24T10:00:00Z",
	expires_at: "2026-12-27T12:00:00Z",
	size_bytes: 3_145_728,
	error: null,
	archives: [
		{ part: 1, vault_name: "Work", size_bytes: 2_097_152, warnings: 0 },
		{ part: 2, vault_name: null, size_bytes: 1_048_576, warnings: 2 },
	],
};

function state(over: Partial<AccountExports> = {}): AccountExports {
	return { enabled: true, exports: [], blocked: null, retry_at: null, ...over };
}

function show(data: AccountExports, ui = <ExportSection />) {
	api.get.mockResolvedValue(data);
	const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
	return render(<QueryClientProvider client={client}>{ui}</QueryClientProvider>);
}

const exportButton = () => screen.findByRole("button", { name: "Export" });

async function startExport() {
	fireEvent.click(await exportButton());
	fireEvent.click(await screen.findByRole("button", { name: "Start export" }));
}

beforeEach(() => {
	vi.clearAllMocks();
	config.billingEnabled = true;
	billing.data.tier = "pro";
});
afterEach(() => vi.unstubAllGlobals());

describe("ExportSection", () => {
	it("shows nothing where exports are switched off", async () => {
		const { container } = show(state({ enabled: false }));
		await waitFor(() => expect(api.get).toHaveBeenCalledWith("/account/exports"));
		expect(container).toBeEmptyDOMElement();
	});

	it("requests an export and shows that it is being made", async () => {
		show(state());
		const running = state({
			exports: [{ ...READY, status: "pending", archives: [] }],
			blocked: "already_running",
		});
		api.post.mockResolvedValue(running);
		await startExport();

		expect(await screen.findByText(/making your export/iu)).toBeInTheDocument();
		expect(api.post).toHaveBeenCalledWith("/account/exports");
		expect(screen.getByRole("button", { name: "Exporting..." })).toBeDisabled();
	});

	it("explains the export first, and starts nothing on cancel", async () => {
		show(state());
		fireEvent.click(await exportButton());
		const dialog = await screen.findByRole("dialog", { name: "Export your data" });
		expect(dialog).toHaveTextContent(/one zip per vault/iu);
		expect(dialog).toHaveTextContent(/email you when it is ready/iu);
		expect(dialog).toHaveTextContent(/within 3 days/iu);

		fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
		await waitFor(() => expect(dialog).not.toBeInTheDocument());
		expect(api.post).not.toHaveBeenCalled();
	});

	it.each([
		["free", /plan includes one export/iu],
		["pro", /once every 24 hours/iu],
	])("says how often the %s plan can export", async (tier, limit) => {
		billing.data.tier = tier;
		show(state());
		fireEvent.click(await exportButton());
		expect(await screen.findByRole("dialog")).toHaveTextContent(limit);
	});

	it("promises no email and no plan limit on a self-hosted server", async () => {
		config.billingEnabled = false;
		billing.data.tier = "free";
		show(state());
		fireEvent.click(await exportButton());
		const dialog = await screen.findByRole("dialog");
		expect(dialog).toHaveTextContent(/come back to this page/iu);
		expect(dialog).not.toHaveTextContent(/email|your plan/iu);
	});

	it("cannot start once the server says no while the dialog is open", async () => {
		api.get.mockResolvedValue(state());
		const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
		render(
			<QueryClientProvider client={client}>
				<ExportSection />
			</QueryClientProvider>,
		);
		fireEvent.click(await exportButton());
		client.setQueryData(["account-exports"], state({ blocked: "already_running" }));
		await waitFor(() =>
			expect(screen.getByRole("button", { name: "Start export" })).toBeDisabled(),
		);
	});

	it.each([
		[true, /we will email you/iu],
		[false, /close this page and come back/iu],
	])("says how you hear about it (billing %s)", async (billed, line) => {
		config.billingEnabled = billed;
		show(state({ exports: [{ ...READY, status: "running", archives: [] }] }));
		expect(await screen.findByText(line)).toBeInTheDocument();
	});

	it("says so when the request fails", async () => {
		show(state());
		api.post.mockRejectedValue(new Error("nope"));
		await startExport();
		await waitFor(() => expect(toast.error).toHaveBeenCalled());
	});

	it("lists each vault's zip with its size, the last day and what is missing", async () => {
		show(state({ exports: [READY] }));
		expect(await screen.findByText("Ready until Dec 27, 2026.")).toBeInTheDocument();
		expect(screen.getByRole("button", { name: "Download Work" })).toBeEnabled();
		expect(screen.getByText("2 MB")).toBeInTheDocument();
		// A vault deleted since has no name to show.
		expect(screen.getByRole("button", { name: "Download Vault" })).toBeEnabled();
		expect(screen.getByText(/2 items could not be exported in full/iu)).toBeInTheDocument();
	});

	it("downloads through a fresh link", async () => {
		const assign = vi.fn();
		vi.stubGlobal("location", { ...window.location, assign });
		show(state({ exports: [READY] }));
		api.post.mockResolvedValue({ url: "https://exports.example/signed" });
		fireEvent.click(await screen.findByRole("button", { name: "Download Work" }));

		await waitFor(() => expect(assign).toHaveBeenCalledWith("https://exports.example/signed"));
		expect(api.post).toHaveBeenCalledWith("/account/exports/e1/parts/1/download");
		expect(api.getBlob).not.toHaveBeenCalled();
	});

	it("downloads through the server where there is no link", async () => {
		show(state({ exports: [READY] }));
		const blob = new Blob(["zip"]);
		api.post.mockResolvedValue({ url: null });
		api.getBlob.mockResolvedValue(blob);
		fireEvent.click(await screen.findByRole("button", { name: "Download Vault" }));

		await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(blob, "engram-export-2.zip"));
		expect(api.getBlob).toHaveBeenCalledWith("/account/exports/e1/parts/2/file");
	});

	it("offers a retry after a failure", async () => {
		show(state({ exports: [{ ...READY, status: "failed", archives: [] }] }));
		expect(await screen.findByText("The last export failed.")).toBeInTheDocument();
		expect(screen.getByRole("button", { name: "Try again" })).toBeEnabled();
	});

	it("says when a vault is too large, and does not ask to try the same again", async () => {
		show(state({ exports: [{ ...READY, status: "failed", error: "too_large", archives: [] }] }));
		expect(await screen.findByText(/vaults is too large to export/iu)).toBeInTheDocument();
		expect(screen.queryByText("The last export failed.")).not.toBeInTheDocument();
		expect(screen.queryByRole("button", { name: "Try again" })).not.toBeInTheDocument();
	});

	it("takes the button away when a download is refused because the export expired", async () => {
		show(state({ exports: [READY] }));
		const button = await screen.findByRole("button", { name: "Download Work" });
		api.get.mockResolvedValue(state({ exports: [{ ...READY, status: "expired", archives: [] }] }));
		api.post.mockRejectedValue(new Error("409"));
		fireEvent.click(button);

		await waitFor(() => expect(toast.error).toHaveBeenCalled());
		await waitFor(() => expect(button).not.toBeInTheDocument());
	});

	it("keeps an earlier zip downloadable when a later export failed", async () => {
		show(state({ exports: [{ ...READY, id: "e2", status: "failed", archives: [] }, READY] }));
		expect(await screen.findByRole("button", { name: "Download Work" })).toBeInTheDocument();
	});

	it.each([
		["lifetime_exceeded", /used the export included in your plan/iu],
		["too_large", /larger than your plan can export/iu],
		["rate_exceeded", /export again on Dec 25, 2026/iu],
	] as const)("blocks up front and says why: %s", async (blocked, why) => {
		show(state({ blocked, retry_at: "2026-12-25T12:00:00Z" }));
		expect(await screen.findByText(why)).toBeInTheDocument();
		expect(await exportButton()).toBeDisabled();
	});

	it("says when there is nothing to export", async () => {
		show(state({ exports: [{ ...READY, archives: [], size_bytes: 0 }] }));
		expect(await screen.findByText(/vaults are empty/iu)).toBeInTheDocument();
	});
});

describe("ExportOffer", () => {
	it("keeps focus in the dialog around it after starting", async () => {
		show(
			state(),
			<Dialog open>
				<DialogContent aria-describedby={undefined}>
					<DialogTitle>Outer</DialogTitle>
					<ExportOffer />
				</DialogContent>
			</Dialog>,
		);
		api.post.mockReturnValue(new Promise(() => undefined));
		await startExport();
		await screen.findByRole("button", { name: "Exporting..." });
		await waitFor(() => expect(screen.getByRole("dialog", { name: "Outer" })).toHaveFocus());
	});

	it("warns that the export goes with the account, and does not submit the form it is near", async () => {
		const onSubmit = vi.fn((e: Event) => e.preventDefault());
		show(
			state(),
			<form onSubmit={(e) => onSubmit(e.nativeEvent)}>
				<ExportOffer />
			</form>,
		);
		api.post.mockResolvedValue(state());
		expect(await screen.findByText(/deletes the export too/iu)).toBeInTheDocument();
		await startExport();
		await waitFor(() => expect(api.post).toHaveBeenCalled());
		expect(onSubmit).not.toHaveBeenCalled();
	});

	it("shows nothing where exports are switched off", async () => {
		const { container } = show(state({ enabled: false }), <ExportOffer />);
		await waitFor(() => expect(api.get).toHaveBeenCalled());
		expect(container).toBeEmptyDOMElement();
	});
});
