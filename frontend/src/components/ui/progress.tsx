import type * as React from "react";

import { cn } from "@/lib/utils";

/** The native `<progress>` in the app's colors. No `value` = indeterminate. */
function Progress({ className, ...props }: React.ComponentProps<"progress">) {
	return (
		<progress
			data-slot="progress"
			className={cn(
				"block h-1.5 w-full appearance-none overflow-hidden rounded-full border-0 bg-muted text-primary",
				"[&::-moz-progress-bar]:rounded-full [&::-moz-progress-bar]:bg-primary",
				"[&::-webkit-progress-bar]:bg-muted [&::-webkit-progress-value]:rounded-full [&::-webkit-progress-value]:bg-primary",
				"motion-safe:indeterminate:animate-pulse motion-safe:[&::-webkit-progress-value]:transition-[width]",
				className,
			)}
			{...props}
		/>
	);
}

export { Progress };
