/** `promise`, or a rejection with `late()` if it has not settled after `ms`. What it
 *  waits for goes on, so nothing with a side effect may hang on its result. */
export function within<T>(promise: Promise<T>, ms: number, late: () => Error): Promise<T> {
	return new Promise((resolve, reject) => {
		const timer = setTimeout(() => reject(late()), ms);
		promise.then(resolve, reject).finally(() => clearTimeout(timer));
	});
}
