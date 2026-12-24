import { useEffect } from "react";

// Clerk draws its own prompts (the "Verification required" one) in <body>,
// outside our dialog. The class is part of Clerk's public theming API.
const CLERK_PROMPT = ".cl-modalBackdrop";
const EVENTS = ["pointerdown", "focusin", "focusout", "wheel", "touchmove"] as const;

function inClerkPrompt(node: EventTarget | null): boolean {
	return node instanceof Element && node.closest(CLERK_PROMPT) !== null;
}

/**
 * Lets a Clerk prompt be used on top of an open modal dialog.
 *
 * Radix listens on `document` and takes a press in the prompt for a click
 * outside the dialog (it closes) and focus there for an escape (it pulls it
 * back). Its scroll lock cancels wheel and touch scrolling there. Stopping those events at <body> hides them from Radix only: React and
 * Clerk listen at or below it. `main.css` gives the prompt its pointer events
 * back, which Radix turns off for all of <body>.
 */
export function useClerkPromptOverDialog(): void {
	useEffect(() => {
		const hide = (e: Event) => {
			const other = e instanceof FocusEvent ? e.relatedTarget : null;
			if (inClerkPrompt(e.target) || inClerkPrompt(other)) {
				e.stopPropagation();
			}
		};
		for (const type of EVENTS) {
			document.body.addEventListener(type, hide);
		}
		return () => {
			for (const type of EVENTS) {
				document.body.removeEventListener(type, hide);
			}
		};
	}, []);
}

/** For `onEscapeKeyDown`: Escape closes the Clerk prompt, not the dialog under it. */
export function keepOpenUnderClerkPrompt(e: Event): void {
	if (document.querySelector(CLERK_PROMPT)) {
		e.preventDefault();
	}
}
