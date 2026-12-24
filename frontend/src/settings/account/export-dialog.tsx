import { useRef } from "react";
import { usePlan } from "@/billing/use-plan";
import { Button } from "@/components/ui/button";
import {
	Dialog,
	DialogClose,
	DialogContent,
	DialogDescription,
	DialogFooter,
	DialogHeader,
	DialogTitle,
	DialogTrigger,
} from "@/components/ui/dialog";
import { useConfig } from "@/config-context";
import { useT } from "@/i18n/locale-provider";
import type { UIText } from "@/i18n/ui-text";

/** The export button. Says how an export works, and what it uses up, before
 *  one is started. */
export function ExportDialog({
	label,
	disabled,
	onConfirm,
}: {
	label: UIText;
	disabled: boolean;
	onConfirm: () => void;
}) {
	const { t } = useT();
	const { billingEnabled } = useConfig();
	const plan = usePlan();
	const trigger = useRef<HTMLButtonElement>(null);

	return (
		<Dialog>
			<DialogTrigger asChild>
				<Button
					ref={trigger}
					type="button"
					variant="outline"
					className="max-sm:w-full"
					disabled={disabled}
				>
					{label}
				</Button>
			</DialogTrigger>
			<DialogContent
				className="max-h-[90dvh] overflow-y-auto"
				onCloseAutoFocus={(e) => {
					// A started export disables the trigger: keep focus in the dialog around it.
					if (trigger.current?.disabled) {
						e.preventDefault();
						trigger.current.closest<HTMLElement>('[role="dialog"]')?.focus();
					}
				}}
			>
				<DialogHeader>
					<DialogTitle>{t("Export your data")}</DialogTitle>
					<DialogDescription>
						{t("You get one zip per vault, with all its notes and files.")}
					</DialogDescription>
				</DialogHeader>
				<ol className="list-decimal space-y-2 pl-5 text-foreground text-sm">
					<li>{t("We make your export in the background. Large vaults take longer.")}</li>
					<li>
						{billingEnabled
							? t("We email you when it is ready. You can close this page.")
							: t("Come back to this page to see when it is ready.")}
					</li>
					<li>{t("Download it here within 3 days. After that we delete it.")}</li>
				</ol>
				{plan ? (
					<p className="text-muted-foreground text-sm">
						{plan.tier === "free"
							? t("Your plan includes one export.")
							: t("You can export once every 24 hours.")}
					</p>
				) : null}
				<DialogFooter>
					<DialogClose asChild>
						<Button type="button" variant="outline">
							{t("Cancel")}
						</Button>
					</DialogClose>
					<DialogClose asChild>
						<Button type="button" disabled={disabled} onClick={onConfirm}>
							{t("Start export")}
						</Button>
					</DialogClose>
				</DialogFooter>
			</DialogContent>
		</Dialog>
	);
}
