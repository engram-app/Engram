import { useEffect, useState } from "react";
import { type FrontmatterEmit, frontmatterEmitter } from "../lib/engram-core";

/**
 * The shared frontmatter writer (engram_core.wasm), for code that needs it
 * synchronously. It loads once per page, when first `enabled`: null until then,
 * "unavailable" when it is refused (no WebAssembly, e.g. iOS Lockdown Mode).
 */
export function useFrontmatterEmitter(enabled = true): FrontmatterEmit | "unavailable" | null {
	const [emit, setEmit] = useState<FrontmatterEmit | "unavailable" | null>(null);
	useEffect(() => {
		if (!enabled) {
			return;
		}
		let live = true;
		frontmatterEmitter().then(
			(loaded) => live && setEmit(() => loaded),
			() => live && setEmit("unavailable"),
		);
		return () => {
			live = false;
		};
	}, [enabled]);
	return emit;
}
