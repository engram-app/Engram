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
	const prevRef = useRef<string | undefined>(undefined);
	const [wipedFor, setWipedFor] = useState<string | undefined>(undefined);
	// Asked once per user: later another tab may change the record under this one.
	const mustWait = useMemo(() => userId !== undefined && holdsOthersData(userId), [userId]);
	useEffect(() => {
		const previous = prevRef.current;
		if (previous === userId) {
			return;
		}
		prevRef.current = userId;
		if (userId === undefined) {
			dropLocalData();
		} else if (!claimLocalData(userId, previous)) {
			takeOverLocalData(userId).then(() => setWipedFor(userId));
		}
	}, [userId]);
	return !mustWait || wipedFor === userId;
}
