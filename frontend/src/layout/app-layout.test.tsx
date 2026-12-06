import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { render, screen } from "@testing-library/react";
import { MemoryRouter, Route, Routes } from "react-router";
import { beforeEach, describe, expect, it, vi } from "vitest";
import type { EngramConfig } from "../config";
import { ConfigProvider } from "../config-context";
import { ThemeProvider } from "../theme/theme-provider";
import AppLayout from "./app-layout";

// AppSidebarPanel reads the billing flag via useIsFreeTier() -> useConfig();
// the layout tree won't mount without a ConfigProvider above it.
const testConfig: EngramConfig = {
	authProvider: "clerk",
	clerkPublishableKey: "",
	billingEnabled: true,
	apiBase: "",
	wsBase: "",
};

const { billingSub } = vi.hoisted(() => ({ billingSub: { status: "active" } }));

vi.mock("../api/queries", async () => {
	const actual = await vi.importActual<typeof import("../api/queries")>("../api/queries");
	// ONE array, not `[]` per call. The real hook is a react-query `select`,
	// which hands back the same reference until the data changes, and the
	// sidebar tree rebuilds on reference change — a fresh array every render
	// makes it rebuild, re-render and rebuild again, forever.
	const noFolders: never[] = [];
	return {
		...actual,
		useBillingStatus: () => ({ data: { subscription: { ...billingSub } } }),
		useSearch: () => ({ data: [], isLoading: false, error: null }),
		// AttachmentUploadProvider and the sidebar read useFolders; stub it so this
		// layout test makes no real fetch.
		useFolders: () => ({ data: noFolders }),
	};
});
vi.mock("../api/use-channel", () => ({ useChannel: () => {} }));

const { preloadNoteChunks } = vi.hoisted(() => ({ preloadNoteChunks: vi.fn() }));
vi.mock("../viewer/note-chunks", () => ({
	preloadNoteChunks,
	// The layout never renders these; the pages import them from here.
	NoteEditor: () => null,
	NotePage: () => null,
	VaultItemPage: () => null,
}));
vi.mock("../auth/use-auth-adapter", () => ({
	useAuthAdapter: () => ({ user: { email: "t@example.com", imageUrl: null }, logout: vi.fn() }),
}));

function renderLayout() {
	const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
	return render(
		<ConfigProvider config={testConfig}>
			<QueryClientProvider client={qc}>
				<ThemeProvider>
					<MemoryRouter initialEntries={["/"]}>
						<Routes>
							<Route path="/" element={<AppLayout />}>
								<Route index element={<div>main-content</div>} />
							</Route>
						</Routes>
					</MemoryRouter>
				</ThemeProvider>
			</QueryClientProvider>
		</ConfigProvider>,
	);
}

describe("AppLayout", () => {
	beforeEach(() => {
		window.matchMedia = vi.fn().mockReturnValue({
			matches: true,
			addEventListener: vi.fn(),
			removeEventListener: vi.fn(),
		}) as any;
	});

	it.each([
		["past_due", "Update payment method"],
		["paused", "Resume subscription"],
	])("shows a billing banner while %s", (status, action) => {
		billingSub.status = status;
		renderLayout();
		expect(screen.getByRole("link", { name: action })).toHaveAttribute(
			"href",
			"/#settings/billing",
		);
		billingSub.status = "active";
	});

	it("shows no billing banner while active", () => {
		renderLayout();
		expect(screen.queryByRole("link", { name: "Update payment method" })).toBeNull();
	});

	it("does NOT render the old top header", () => {
		renderLayout();
		// AppHeader uniquely rendered <nav aria-label="Main navigation">; the new
		// layout uses <nav aria-label="App navigation"> on the Rail.
		expect(screen.queryByRole("navigation", { name: "Main navigation" })).toBeNull();
	});

	it("renders the rail navigation", () => {
		renderLayout();
		expect(screen.getByRole("navigation", { name: "App navigation" })).toBeInTheDocument();
	});

	it("renders the outlet content in the main pane", () => {
		renderLayout();
		expect(screen.getByText("main-content")).toBeInTheDocument();
	});

	// The editor chunk is ~1358 ms on the first note open (#1317) and the user
	// spends that time staring at a spinner. Fetching it while they are still
	// picking a file costs nothing — the network is idle and the layout is
	// already painted.
	it("warms the note-viewing chunks once the layout is up", async () => {
		renderLayout();
		// happy-dom has no requestIdleCallback, so this exercises the setTimeout
		// fallback — the same branch Safari takes. waitFor covers the tick.
		await vi.waitFor(() => expect(preloadNoteChunks).toHaveBeenCalled());
	});
});
