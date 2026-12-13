/** Trailing-edge coalescer: `run` fires once `waitMs` after the last
 *  `schedule()`, and no later than `maxWaitMs` after the first, so a stream
 *  that never pauses cannot postpone it forever. */
export function createCoalescer(
	run: () => void,
	{ waitMs, maxWaitMs }: { waitMs: number; maxWaitMs: number },
) {
	let timer: ReturnType<typeof setTimeout> | undefined;
	let deadline: number | undefined;
	const cancel = () => {
		clearTimeout(timer);
		deadline = undefined;
	};
	const schedule = () => {
		const now = Date.now();
		deadline ??= now + maxWaitMs;
		clearTimeout(timer);
		timer = setTimeout(
			() => {
				deadline = undefined;
				run();
			},
			Math.min(waitMs, deadline - now),
		);
	};
	return { schedule, cancel };
}
