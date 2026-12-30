import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, screen, within } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { RecentAccess } from "./recent-access";
import type { SecurityEvent, SecurityEventsPage } from "./use-security-events";

const get = vi.hoisted(() => vi.fn());
vi.mock("@/api/client", () => ({ api: { get } }));

function event(id: string, fields: Partial<SecurityEvent>): SecurityEvent {
	return {
		id,
		kind: "app_connected",
		name: "Claude",
		connection: null,
		inserted_at: "2026-12-28T09:05:00Z",
		...fields,
	};
}

function page(events: SecurityEvent[], next_cursor: string | null = null): SecurityEventsPage {
	return { events, next_cursor };
}

function show() {
	const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
	render(
		<QueryClientProvider client={qc}>
			<RecentAccess />
		</QueryClientProvider>,
	);
	return qc;
}

beforeEach(() => {
	get.mockReset();
});

describe("RecentAccess", () => {
	it("says what happened to what, and when, for every kind", async () => {
		get.mockResolvedValue(
			page([
				event("1", { kind: "app_connected", name: "Claude" }),
				event("2", { kind: "device_linked", name: "Laptop" }),
				event("3", { kind: "api_key_created", name: "ci" }),
				event("4", { kind: "api_key_revoked", name: "ci" }),
				event("5", { kind: "connection_revoked", name: "Cursor", connection: "app" }),
				event("6", { kind: "connection_revoked", name: null, connection: "device" }),
				event("7", { kind: "from_a_newer_server", name: "x" }),
			]),
		);
		show();

		const rows = await screen.findAllByRole("listitem");
		const labels = [
			["Claude", "App connected"],
			["Laptop", "Device linked"],
			["ci", "API key created"],
			["ci", "API key revoked"],
			["Cursor", "App disconnected"],
			["Unnamed", "Device removed"],
			["x", "Access changed"],
		];
		expect(rows).toHaveLength(labels.length);
		for (const [i, [name, label]] of labels.entries()) {
			const row = within(rows[i]!);
			expect(row.getByText(name!)).toBeInTheDocument();
			expect(row.getByText(label!)).toBeInTheDocument();
			expect(row.getByText(/2026/).closest("time")).toHaveAttribute(
				"datetime",
				"2026-12-28T09:05:00Z",
			);
		}
	});

	it("starts short and loads the next page on request", async () => {
		get
			.mockResolvedValueOnce(page([event("1", { name: "First" })], "c+1"))
			.mockResolvedValueOnce(page([event("2", { name: "Second" })]));
		show();

		fireEvent.click(await screen.findByRole("button", { name: "Show more" }));
		expect(await screen.findByText("Second")).toBeInTheDocument();
		expect(screen.getByText("First")).toBeInTheDocument();
		expect(screen.queryByRole("button", { name: "Show more" })).toBeNull();
		expect(get.mock.calls.map(([path]) => path)).toEqual([
			"/security-events?limit=5",
			"/security-events?limit=20&cursor=c%2B1",
		]);
	});

	it("says so when there is nothing", async () => {
		get.mockResolvedValue(page([]));
		show();
		expect(await screen.findByText("Nothing yet.")).toBeInTheDocument();
	});

	it("a failed load is not shown as an empty list, and can be retried", async () => {
		get.mockRejectedValueOnce(new Error("offline"));
		get.mockResolvedValueOnce(page([event("1", {})]));
		show();

		expect(await screen.findByRole("alert")).toBeInTheDocument();
		expect(screen.queryByText("Nothing yet.")).toBeNull();
		fireEvent.click(screen.getByRole("button", { name: "Try again" }));
		expect(await screen.findByText("Claude")).toBeInTheDocument();
	});

	it("is read again when the connections change", async () => {
		get.mockResolvedValueOnce(page([]));
		get.mockResolvedValueOnce(page([event("1", { kind: "api_key_created", name: "new key" })]));
		const qc = show();
		await screen.findByText("Nothing yet.");

		// What creating or revoking a connection invalidates.
		await qc.invalidateQueries({ queryKey: ["connections"] });
		expect(await screen.findByText("new key")).toBeInTheDocument();
	});
});
