import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { NoServerRowError } from "../crdt/op-dispatch";
import { setActiveVaultId } from "./active-vault";
import { requestVaultId } from "./request-vault";
import { LIST_WAIT_MS, makeServerRow } from "./server-row";

const { get } = vi.hoisted(() => ({ get: vi.fn() }));
vi.mock("./client", async () => ({
	...(await vi.importActual<object>("./client")),
	api: { get },
}));

const list = (path: string) => ({ notes: [{ id: "n", path, updated_at: "2027-01-01" }] });
const never = () => new Promise(() => undefined);
const after = (ms: number, path: string) => () =>
	new Promise((resolve) => setTimeout(() => resolve(list(path)), ms));
const wait = (ms: number) => vi.advanceTimersByTimeAsync(ms);
/** What became of `promise` until now. */
function watch(promise: Promise<unknown>) {
	const seen: { value?: unknown; error?: unknown } = {};
	promise.then(
		(value) => Object.assign(seen, { value }),
		(error: unknown) => Object.assign(seen, { error }),
	);
	return seen;
}

beforeEach(() => {
	vi.useFakeTimers();
	get.mockReset();
	setActiveVaultId("vault-A");
});
afterEach(() => {
	setActiveVaultId(null);
	vi.useRealTimers();
});

it("a list that hangs is asked for a second time, and that answer counts", async () => {
	get.mockImplementationOnce(never).mockImplementationOnce(after(100, "a.md"));
	const row = watch(makeServerRow("vault-A")("n"));
	await wait(LIST_WAIT_MS + 100);
	expect(get).toHaveBeenCalledTimes(2);
	expect(row.value).toMatchObject({ path: "a.md" });
});

it("a list that always hangs holds an op up for two waits, and the next ones not at all", async () => {
	get.mockImplementation(never);
	const serverRow = makeServerRow("vault-A");
	const first = watch(serverRow("n"));
	await wait(2 * LIST_WAIT_MS);
	expect(first.error).toBeInstanceOf(NoServerRowError);
	const next = watch(serverRow("m"));
	await wait(0);
	expect(next.error).toBeInstanceOf(NoServerRowError);
	expect(get).toHaveBeenCalledTimes(2);
	await wait(60_000);
	watch(serverRow("n"));
	expect(get).toHaveBeenCalledTimes(3); // the hung one is given up
	expect(get.mock.calls[0]?.[1].signal.aborted).toBe(true);
});

it("a list that comes after the wait is used by the next try", async () => {
	get.mockImplementationOnce(after(20_000, "a.md")).mockImplementation(never);
	const serverRow = makeServerRow("vault-A");
	watch(serverRow("n"));
	await wait(25_000);
	const next = watch(serverRow("n"));
	await wait(0);
	expect(next.value).toMatchObject({ path: "a.md" });
});

it("a list that came long ago is not used: the note may be newer", async () => {
	get.mockImplementationOnce(after(20_000, "old.md")).mockImplementationOnce(never);
	const serverRow = makeServerRow("vault-A");
	watch(serverRow("n"));
	await wait(58_000);
	const next = watch(serverRow("n"));
	await wait(0);
	expect(next.error).toBeInstanceOf(NoServerRowError);
	get.mockImplementationOnce(after(0, "new.md"));
	const last = watch(serverRow("n"));
	await wait(1);
	expect(last.value).toMatchObject({ path: "new.md" });
});

it("a failed list is an ordinary error, at once", async () => {
	get.mockRejectedValue(new Error("500"));
	const row = watch(makeServerRow("vault-A")("n"));
	await wait(0);
	expect(row.error).toEqual(new Error("500"));
	await wait(LIST_WAIT_MS);
	expect(get).toHaveBeenCalledTimes(1);
});

it("asks for its own vault, the second time too", async () => {
	const vaults: unknown[] = [];
	get.mockImplementation(() => {
		vaults.push(requestVaultId());
		return never();
	});
	watch(makeServerRow("vault-A")("n"));
	setActiveVaultId("vault-B");
	await wait(LIST_WAIT_MS);
	expect(vaults).toEqual(["vault-A", "vault-A"]);
});
