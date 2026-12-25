import { afterEach, describe, expect, it, vi } from "vitest";
import { createSocketToken } from "./socket-token";

/** A getToken whose answers the test releases by hand, in any order. */
function manualMint() {
	const answers: ((t: string | null) => void)[] = [];
	const getToken = vi.fn(() => new Promise<string | null>((r) => answers.push(r)));
	return { getToken, answers };
}

afterEach(() => {
	vi.useRealTimers();
});

describe("createSocketToken", () => {
	it("a late answer from an abandoned refresh does not replace the newer token", async () => {
		vi.useFakeTimers({ toFake: ["performance"] });
		const { getToken, answers } = manualMint();
		const token = createSocketToken(getToken, "tok-0");

		const first = token.refreshAfterError();
		vi.advanceTimersByTime(30_000);
		const second = token.refreshAfterError();
		answers[1]!("tok-NEW");
		await second;
		answers[0]!("tok-OLD");
		await first;

		expect(token.current()).toBe("tok-NEW");
	});

	it("takes a slow answer when nothing newer has answered yet", async () => {
		vi.useFakeTimers({ toFake: ["performance"] });
		const { getToken, answers } = manualMint();
		const token = createSocketToken(getToken, "tok-0");

		const first = token.refreshAfterError();
		vi.advanceTimersByTime(30_000);
		const second = token.refreshAfterError();
		answers[0]!("tok-1");
		await first;
		expect(token.current()).toBe("tok-1");

		answers[1]!("tok-2");
		await second;
		expect(token.current()).toBe("tok-2");
	});

	it("a clock set back does not stall refreshes", async () => {
		vi.useFakeTimers({ toFake: ["Date", "performance"] });
		const { getToken } = manualMint();
		const token = createSocketToken(getToken, "tok-0");

		token.refreshAfterError(); // hangs
		vi.setSystemTime(Date.now() - 3_600_000);
		vi.advanceTimersByTime(30_000);
		token.refreshAfterError();

		expect(getToken).toHaveBeenCalledTimes(2);
	});

	it("renew reports whether its answer is still the newest", async () => {
		const token = createSocketToken(async () => null, "tok-0");
		const older = manualMint();
		const slow = token.renew(older.getToken);

		expect(await token.renew(async () => "tok-NEW")).toBe(true);
		older.answers[0]!("tok-OLD");

		expect(await slow).toBe(false);
		expect(token.current()).toBe("tok-NEW");
	});

	it("keeps the previous token when there is none to mint", async () => {
		const token = createSocketToken(async () => null, "tok-0");
		expect(await token.renew(async () => null)).toBe(true);
		expect(token.current()).toBe("tok-0");
	});
});
