import * as Y from "yjs";
import { toB64 } from "@/lib/base64";

/** The state vector of a document with nothing in it. */
export const EMPTY_SV = toB64(Y.encodeStateVector(new Y.Doc()));

/** What a refused delete says about the note as it is now. */
export interface Refusal {
	/** The date in the note's row. It is written up to a minute after someone types. */
	updatedAt?: string;
	/** The state vector of the live text, if all of it is in the row, so under
	 *  `updatedAt`. Absent while there is unsaved typing, and from a server that
	 *  does not say. */
	savedSv?: string;
}

export function refusalOf(reply: unknown): Refusal {
	if (typeof reply !== "object" || reply === null) {
		return {};
	}
	const row = "change" in reply ? reply.change : null;
	const saved = "unsaved_edits" in reply && reply.unsaved_edits === false;
	return {
		updatedAt:
			typeof row === "object" &&
			row !== null &&
			"updated_at" in row &&
			typeof row.updated_at === "string"
				? row.updated_at
				: undefined,
		savedSv:
			saved && "state_vector" in reply && typeof reply.state_vector === "string"
				? reply.state_vector
				: undefined,
	};
}
