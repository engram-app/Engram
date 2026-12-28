import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { MemoryRouter, useLocation } from "react-router";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { ActiveVaultsSection } from "./active-vaults-section";

// Records the router's current hash so a test can prove a click actually
// navigated (via history.push), not merely that the link's href looked right.
function LocationProbe() {
	const loc = useLocation();
	return <output data-testid="loc-hash">{loc.hash}</output>;
}

function renderSection() {
	return render(
		<MemoryRouter>
			<LocationProbe />
			<ActiveVaultsSection />
		</MemoryRouter>,
	);
}

const deleteMutate = vi.fn();
const updateMutate = vi.fn();
const work: { index_name?: string | null; [key: string]: unknown } = {
	id: 1,
	name: "Work",
	slug: "work",
	is_default: true,
	created_at: "",
	encrypted: true,
	encryption_status: "none",
	encrypted_at: null,
	decrypt_requested_at: null,
	last_toggle_at: null,
	cooldown_days: null,
	note_count: 12,
	attachment_count: 3,
};
const vaults = [
	work,
	{
		id: 2,
		name: "Personal",
		slug: "personal",
		is_default: false,
		created_at: "",
		encrypted: true,
		encryption_status: "none",
		encrypted_at: null,
		decrypt_requested_at: null,
		last_toggle_at: null,
		cooldown_days: null,
		note_count: 0,
		attachment_count: 0,
	},
];

const billingState = { current: { caps: { vaults: null } } as { caps: { vaults: number | null } } };

vi.mock("@/api/queries", () => ({
	useVaults: () => ({ data: vaults, isLoading: false }),
	useDeleteVault: () => ({ mutate: deleteMutate, isPending: false }),
	useUpdateVault: () => ({ mutate: updateMutate, isPending: false }),
	useBillingStatus: () => ({ data: billingState.current }),
}));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

describe("ActiveVaultsSection", () => {
	beforeEach(() => {
		vi.clearAllMocks();
		billingState.current = { caps: { vaults: null } };
	});

	it("lists vaults with counts and marks the default", () => {
		renderSection();
		const workRow = within(screen.getByText("Work").closest("tr") as HTMLElement);
		expect(workRow.getByText("12")).toBeInTheDocument();
		expect(workRow.getByText("3")).toBeInTheDocument();
		expect(screen.getByText("Default")).toBeInTheDocument();
	});

	it("opens the delete dialog and deletes after typing the name", async () => {
		renderSection();
		const workRow = within(screen.getByText("Work").closest("tr") as HTMLElement);
		fireEvent.click(workRow.getByRole("button", { name: /delete .*work/iu }));
		const confirmBtn = screen.getByRole("button", { name: /delete vault/iu });
		expect(confirmBtn).toBeDisabled();
		fireEvent.change(screen.getByLabelText(/type .*work.* to confirm/iu), {
			target: { value: "Work" },
		});
		fireEvent.click(confirmBtn);
		await waitFor(() => expect(deleteMutate).toHaveBeenCalledWith(1, expect.anything()));
	});

	it("sets a non-default vault as default", () => {
		renderSection();
		fireEvent.click(screen.getByRole("button", { name: /set .*personal.* as default/iu }));
		expect(updateMutate).toHaveBeenCalledWith({ id: 2, is_default: true }, expect.anything());
	});

	it("shows the upgrade banner and hides New vault when at Free cap", () => {
		// 2 vaults in setup; pin Free cap=1 so we're over.
		billingState.current = { caps: { vaults: 1 } };
		renderSection();
		expect(screen.queryByRole("button", { name: /new vault/iu })).not.toBeInTheDocument();
		expect(screen.getByText(/Free plan allows 1 vault/iu)).toBeInTheDocument();
		expect(screen.getByRole("link", { name: /upgrade/iu })).toBeInTheDocument();
		// Counter in the section title surfaces N / cap.
		expect(screen.getByText(/Vaults \(2 \/ 1\)/iu)).toBeInTheDocument();
	});

	it("Upgrade CTA click actually navigates (not just a correct href)", () => {
		billingState.current = { caps: { vaults: 1 } };
		renderSection();
		expect(screen.getByTestId("loc-hash")).toHaveTextContent("");
		fireEvent.click(screen.getByRole("link", { name: /upgrade/iu }));
		expect(screen.getByTestId("loc-hash")).toHaveTextContent("#settings/billing");
	});

	it("keeps New vault enabled when below cap", () => {
		billingState.current = { caps: { vaults: 5 } };
		renderSection();
		expect(screen.getByRole("button", { name: /new vault/iu })).toBeInTheDocument();
		expect(screen.queryByText(/Free plan allows/iu)).not.toBeInTheDocument();
		expect(screen.getByText(/Vaults \(2 \/ 5\)/iu)).toBeInTheDocument();
	});

	it("the pencil edits the vault name and the index note name together", () => {
		work.index_name = "_index.md";
		renderSection();
		fireEvent.click(screen.getByRole("button", { name: /edit work/iu }));
		fireEvent.change(screen.getByLabelText("Vault name"), { target: { value: "Job" } });
		fireEvent.change(screen.getByLabelText("Index note name"), { target: { value: " _inhalt " } });
		fireEvent.click(screen.getByRole("button", { name: "Save" }));
		expect(updateMutate).toHaveBeenCalledExactlyOnceWith(
			{ id: 1, name: "Job", index_name: "_inhalt" },
			expect.anything(),
		);
	});

	it("sends only the name that changed, and nothing on cancel", () => {
		work.index_name = "_index.md";
		renderSection();
		fireEvent.click(screen.getByRole("button", { name: /edit work/iu }));
		fireEvent.change(screen.getByLabelText("Vault name"), { target: { value: "Job" } });
		fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
		expect(updateMutate).not.toHaveBeenCalled();
		fireEvent.click(screen.getByRole("button", { name: /edit work/iu }));
		fireEvent.change(screen.getByLabelText("Index note name"), { target: { value: "" } });
		fireEvent.click(screen.getByRole("button", { name: "Save" }));
		expect(updateMutate).toHaveBeenCalledExactlyOnceWith(
			{ id: 1, index_name: "" },
			expect.anything(),
		);
	});

	it("says to rename the notes only when the name did change", async () => {
		const { toast } = await import("sonner");
		work.index_name = "_index.md";
		renderSection();
		for (const [saved, times] of [
			["_index.md", 0],
			["_inhalt.md", 1],
		] as const) {
			fireEvent.click(screen.getByRole("button", { name: /edit work/iu }));
			fireEvent.change(screen.getByLabelText("Index note name"), { target: { value: "x" } });
			fireEvent.click(screen.getByRole("button", { name: "Save" }));
			const { onSuccess } = updateMutate.mock.lastCall?.[1] ?? {};
			act(() => onSuccess({ vault: { ...work, index_name: saved } }));
			expect(toast.success).toHaveBeenCalledTimes(times);
		}
	});

	it("shows no index note name where the server has none", () => {
		work.index_name = null;
		renderSection();
		expect(screen.queryByText(/index notes/iu)).not.toBeInTheDocument();
		fireEvent.click(screen.getByRole("button", { name: /edit work/iu }));
		expect(screen.queryByLabelText("Index note name")).not.toBeInTheDocument();
	});
});
