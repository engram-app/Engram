import { Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { useT } from "@/i18n/locale-provider";
import { notify } from "@/lib/notify";
import { useResumeSubscription } from "../api/queries";

/** The way back for a paused subscription (payment recovery ran out). */
export default function PausedSubscriptionCard({
	onUpdatePayment,
}: {
	onUpdatePayment: () => void;
}) {
	const { t } = useT();
	const resume = useResumeSubscription();

	return (
		<section className="space-y-3 rounded-lg border border-border bg-card p-6">
			<h2 className="font-semibold text-foreground text-lg">{t("Your subscription is paused")}</h2>
			<p className="text-muted-foreground text-sm">
				{t(
					"Resuming charges your saved card now and starts a new billing period. If your card has changed, update it first.",
				)}
			</p>
			<footer className="flex flex-wrap gap-3">
				<Button
					disabled={resume.isPending || resume.isSuccess}
					onClick={() =>
						resume.mutate(undefined, {
							onError: () =>
								notify.error(
									t("Could not resume. Please update your payment method and try again."),
								),
						})
					}
				>
					{Boolean(resume.isPending) && <Loader2 aria-hidden className="size-3 animate-spin" />}
					{t("Resume subscription")}
				</Button>
				<Button variant="outline" onClick={onUpdatePayment}>
					{t("Update payment method")}
				</Button>
			</footer>
		</section>
	);
}
