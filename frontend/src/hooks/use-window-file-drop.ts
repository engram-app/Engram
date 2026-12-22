import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";

/** Makes the whole window a drop zone while `enabled`: a file dropped anywhere
 *  goes to `onFiles` instead of the browser navigating to it. `dragging` is
 *  true while files hover; `take` hands files to the latest `onFiles`. */
export function useWindowFileDrop(onFiles: (files: File[]) => void, enabled = true) {
	const [dragging, setDragging] = useState(false);
	// A layout effect, so the handler is current in the same commit that shows
	// the picker: a passive effect runs later, and a file chosen in between was
	// silently dropped.
	const latest = useRef(onFiles);
	useLayoutEffect(() => {
		latest.current = onFiles;
	});
	useEffect(() => {
		if (!enabled) {
			return;
		}
		const over = (e: DragEvent) => {
			e.preventDefault();
			setDragging(e.dataTransfer?.types.includes("Files") ?? false);
		};
		const leave = (e: DragEvent) => {
			// Null = the pointer left the window, not just one element in it.
			if (e.relatedTarget === null) {
				setDragging(false);
			}
		};
		const drop = (e: DragEvent) => {
			e.preventDefault();
			setDragging(false);
			latest.current(Array.from(e.dataTransfer?.files ?? []));
		};
		window.addEventListener("dragover", over);
		window.addEventListener("dragleave", leave);
		window.addEventListener("drop", drop);
		return () => {
			window.removeEventListener("dragover", over);
			window.removeEventListener("dragleave", leave);
			window.removeEventListener("drop", drop);
		};
	}, [enabled]);
	const take = useCallback((files: File[]) => latest.current(files), []);
	return { dragging, take };
}
