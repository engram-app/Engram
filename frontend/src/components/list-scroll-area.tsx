import type * as React from "react";
import { ScrollArea } from "@/components/ui/scroll-area";
import { cn } from "@/lib/utils";

/** The one part of a card that shrinks and scrolls, so the header and buttons
 *  around it stay in view: a direct child of a capped flex column (AuthPanel
 *  `scroll={false}`, a dialog). The viewport is a flex child, not
 *  `height: 100%`: under a max-height the root's height is not definite, so a
 *  percentage resolves to the content and the list spills past the footer. */
export function ListScrollArea({
	className,
	...props
}: Omit<React.ComponentProps<typeof ScrollArea>, "viewportClassName">) {
	return (
		<ScrollArea
			className={cn("flex min-h-0 flex-1 flex-col", className)}
			viewportClassName="min-h-0 flex-1"
			{...props}
		/>
	);
}
