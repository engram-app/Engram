import { directUpload, type UploadOpts, type UploadResult } from "../api/attachment-transfer";
import { ApiError } from "../api/client";
import { linkPath, MAX_SUFFIX, suffixedName } from "./names";

/** Files whose save was asked for and never answered. Sending one again would
 *  find its own first copy there and land as `name (1).ext`. */
const unanswered = new WeakMap<File, { name: string; check: () => Promise<UploadResult | null> }>();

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
 *  `name (5).ext`; after that the last `exists` error is thrown. A file whose
 *  last try lost its answer while saving is asked about first. */
export async function uploadIntoFolder(
	file: File,
	folder: string,
	opts: UploadOpts = {},
	upload: typeof directUpload = directUpload,
): Promise<Uploaded> {
	const before = unanswered.get(file);
	if (before) {
		const saved = await before.check();
		unanswered.delete(file);
		if (saved) {
			return { name: before.name };
		}
	}
	let last: unknown;
	for (let n = 0; n <= MAX_SUFFIX; n++) {
		const name = n === 0 ? file.name : suffixedName(file.name, n);
		try {
			await upload(file, linkPath(folder, name), {
				...opts,
				onCompleting: (check) => unanswered.set(file, { name, check }),
			});
			unanswered.delete(file);
			return { name };
		} catch (e) {
			if (!isExists(e)) {
				throw e;
			}
			unanswered.delete(file);
			last = e;
		}
	}
	throw last;
}
