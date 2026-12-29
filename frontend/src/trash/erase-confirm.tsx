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

/** The last question before something in the trash is erased for good. */
export function EraseConfirm({
	open,
	onOpenChange,
	title,
	description,
	action,
	onConfirm,
}: {
	open: boolean;
	onOpenChange: (open: boolean) => void;
	title: string;
	description: string;
	action: string;
	onConfirm: () => void;
}) {
	const { t } = useT();
	return (
		<Dialog open={open} onOpenChange={onOpenChange}>
			<DialogContent showCloseButton={false}>
				<DialogTitle className="break-words text-base">{title}</DialogTitle>
				<DialogDescription>{description}</DialogDescription>
				<DialogFooter>
					<DialogClose asChild>
						<Button variant="outline">{t("Cancel")}</Button>
					</DialogClose>
					<Button
						variant="destructive"
						onClick={() => {
							onOpenChange(false);
							onConfirm();
						}}
					>
						{action}
					</Button>
				</DialogFooter>
			</DialogContent>
		</Dialog>
	);
}
