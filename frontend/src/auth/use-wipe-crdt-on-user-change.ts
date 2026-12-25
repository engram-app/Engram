import { useEffect, useMemo, useRef, useState } from "react";
import {
	claimLocalData,
	dropLocalData,
	holdsOthersData,
	takeOverLocalData,
} from "./local-data-owner";

/** Delete all CRDT IndexedDB content, and the local search history, when the
 *  authenticated user changes: on sign-out, on a switch, and on a page load
 *  where the last user on this browser was someone else.
 *
 *  Returns whether `userId` may use the local stores. The auth provider must
 *  report "not loaded" until then: a store opened earlier would be deleted with
 *  the old ones. */
export function useWipeCrdtOnUserChange(userId: string | undefined): boolean {
	// One per sign-in, so an answer for an earlier one is told apart, also when the
	// same user comes back. Asked once: another tab may change the record later.
	const visit = useMemo(
		() => ({ userId, mustWait: userId !== undefined && holdsOthersData(userId) }),
		[userId],
	);
	const current = useRef<typeof visit | undefined>(undefined);
	const hadUser = useRef(false);
	const [wiped, setWiped] = useState<typeof visit | undefined>(undefined);
	useEffect(() => {
		const previous = current.current?.userId;
		current.current = visit;
		if (previous === visit.userId) {
			return;
		}
		if (visit.userId === undefined) {
			if (previous !== undefined) {
				dropLocalData(previous);
			}
			return;
		}
		const late = hadUser.current;
		hadUser.current = true;
		const ready = claimLocalData(visit.userId, previous)
			? Promise.resolve() // another tab finished it since the render
			: takeOverLocalData(visit.userId, previous, late);
		if (visit.mustWait) {
			ready.then(() => {
				if (current.current === visit) {
					setWiped(visit);
				}
			});
		}
	}, [visit]);
	return !visit.mustWait || wiped === visit;
}
