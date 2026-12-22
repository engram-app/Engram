import { fileStem } from "../viewer/attachment-preview";

/** Longest name passed to a model; the middle of a longer one is cut. */
const QUOTED_MAX = 100;
const QUOTED_TAIL = 20;

/** Most `name (n).ext` attempts after the first name is taken. */
export const MAX_SUFFIX = 5;

/** `name.ext` with ` (n)` before the extension; a dotfile has none. */
export function suffixedName(name: string, n: number): string {
	const { stem, ext } = fileStem(name);
	return `${stem} (${n})${ext}`;
}

/** The target path for a file name inside the link's folder. */
export function linkPath(folder: string, name: string): string {
	return folder ? `${folder}/${name}` : name;
}

/** A note's name (the server's `note_path` refusal), told before any upload. */
export function isNoteName(name: string): boolean {
	return /\.(?:md|canvas)$/iu.test(name.trimEnd());
}

/** A file or folder name for a text a model reads: anyone can have chosen it,
 *  so it is quoted, on one line, without control or invisible characters. */
export function quotedName(name: string): string {
	const chars = Array.from(name.replace(/[\p{C}\p{Zl}\p{Zp}\p{DI}]/gu, "").replaceAll('"', "'"));
	const short =
		chars.length > QUOTED_MAX
			? [...chars.slice(0, QUOTED_MAX - QUOTED_TAIL - 1), "…", ...chars.slice(-QUOTED_TAIL)]
			: chars;
	return `"${short.join("")}"`;
}
