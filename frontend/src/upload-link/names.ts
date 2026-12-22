import { fileStem } from "../viewer/attachment-preview";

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

/** A note, which goes through the note tools and never lands as a file. */
export function isNoteName(name: string): boolean {
	return /\.md$/iu.test(name.trimEnd());
}
