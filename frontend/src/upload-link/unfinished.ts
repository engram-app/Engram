import type { UploadResume } from "../api/attachment-transfer";

/** Uploads a lost connection cut short, by file, with the name they were
 *  going to: the next try goes on with the same session. A new one would use
 *  another file of the link's limit, and could find its own first copy saved
 *  and land as `name (1).ext`. */
export const unfinished = new WeakMap<File, { n: number; resume: UploadResume }>();

/** The next try of this file goes on with a session the link already counted. */
export function isResumable(file: File): boolean {
	return unfinished.get(file)?.resume.again !== undefined;
}
