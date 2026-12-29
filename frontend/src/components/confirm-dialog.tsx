import { Button } from "@/components/ui/button";
import {
	Dialog,
	DialogClose,
	DialogContent,
	DialogDescription,
	DialogFooter,
	DialogTitle,
} from "@/components/ui/dialog";
import { useT } from "@/i18n/locale-provider";
import { cn } from "@/lib/utils";

/** The question before something is deleted: Cancel, or the destructive
 *  `action`. The caller closes it, on `onCancel` and on `onConfirm`. */
export function ConfirmDialog({
	open = true,
	title,
	description = null,
	action,
	small = false,
	onConfirm,
	onCancel,
}: {
	open?: boolean;
	title: string;
	description?: string | null;
	action: string;
	/** Smaller text, for a question over a dense list. */
	small?: boolean;
	onConfirm: () => void;
	onCancel: () => void;
}) {
	const { t } = useT();
	return (
		<Dialog open={open} onOpenChange={(next) => !next && onCancel()}>
			<DialogContent
				showCloseButton={false}
				{...(description === null ? { "aria-describedby": undefined } : {})}
			>
				<DialogTitle className={small ? "text-sm" : "break-words text-base"}>{title}</DialogTitle>
				{description === null ? null : (
					<DialogDescription className={cn(small && "text-xs")}>{description}</DialogDescription>
				)}
				<DialogFooter>
					<DialogClose asChild>
						<Button variant="outline">{t("Cancel")}</Button>
					</DialogClose>
					<Button variant="destructive" onClick={onConfirm}>
						{action}
					</Button>
				</DialogFooter>
			</DialogContent>
		</Dialog>
	);
}
