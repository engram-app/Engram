import { directUpload, type UploadOpts, type UploadResume } from "../api/attachment-transfer";
import { ApiError } from "../api/client";
import { linkPath, MAX_SUFFIX, suffixedName } from "./names";

/** Uploads a lost connection cut short, by file, with the name they were
 *  going to: the next try goes on with the same session. A new one would use
 *  another file of the link's limit, and could find its own first copy saved
 *  and land as `name (1).ext`. */
const unfinished = new WeakMap<File, { n: number; resume: UploadResume }>();

/** The next try of this file goes on with a session the link already counted. */
export function isResumable(file: File): boolean {
	return unfinished.get(file)?.resume.again !== undefined;
}

/** The server refused the path because a file is already there. */
export function isExists(e: unknown): boolean {
	return (
		e instanceof ApiError && e.status === 409 && (e.code === "exists" || e.message === "exists")
	);
}

/** The path a file ended up at. */
export interface Uploaded {
	name: string;
}

/** Upload one file into the link's folder with the shared direct-upload
 *  module. A name that exists is retried as `name (1).ext` up to
 *  `name (5).ext`; after that the last `exists` error is thrown. */
export async function uploadIntoFolder(
	file: File,
	folder: string,
	opts: UploadOpts = {},
	upload: typeof directUpload = directUpload,
): Promise<Uploaded> {
	const before = unfinished.get(file);
	const { n: from, resume } = before?.resume.again ? before : { n: 0, resume: {} };
	let last: unknown;
	for (let n = from; n <= MAX_SUFFIX; n++) {
		const name = n === 0 ? file.name : suffixedName(file.name, n);
		unfinished.set(file, { n, resume });
		try {
			await upload(file, linkPath(folder, name), { ...opts, resume });
			unfinished.delete(file);
			return { name };
		} catch (e) {
			if (!isExists(e)) {
				throw e;
			}
			last = e;
		}
	}
	throw last;
}
