import { act, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { heldOpsChanged, setHeldOps } from "./held-ops";
import type { CrdtOp } from "./op-queue";
import { UnsentBanner } from "./unsent-banner";

const op = { id: "1", kind: "text", docId: "a", payload: {}, enqueuedAt: 0, attempts: 0 } as CrdtOp;
let pending: CrdtOp[] = [];
const change = (ops: CrdtOp[]) =>
	act(() => {
		pending = ops;
		heldOpsChanged();
	});

beforeEach(() => {
	vi.useFakeTimers();
	setHeldOps({ vaultId: "v", pending: () => pending, isLive: () => false, sendNow: vi.fn() });
});
afterEach(() => {
	change([]);
	setHeldOps(null);
	vi.useRealTimers();
});

it("tells after a few seconds that changes are not sent, and goes away once they are", () => {
	render(<UnsentBanner />);
	change([op, { ...op, docId: "b" }]);
	expect(screen.queryByRole("status")).toBeNull();
	act(() => vi.advanceTimersByTime(5000));
	expect(screen.getByRole("status")).toHaveTextContent(
		"2 changes saved in this browser, waiting to be sent",
	);
	change([]);
	expect(screen.queryByRole("status")).toBeNull();
	change([op]); // starts over
	expect(screen.queryByRole("status")).toBeNull();
});
