import { AlertCircle, Info, TriangleAlert, X } from "lucide-react";
import type * as React from "react";
import { Link } from "react-router";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { useT } from "@/i18n/locale-provider";
import type { SubscriptionAlertData } from "@/lib/paddle-types";
import { type AlertVariant, deriveSubscriptionAlert } from "@/lib/subscription-alert-utils";
import { cn } from "@/lib/utils";

const VARIANT_CONFIG: Record<AlertVariant, { icon: React.ElementType; className: string }> = {
	destructive: {
		icon: AlertCircle,
		className: "border-destructive/50 bg-destructive/15 text-destructive [&>svg]:text-destructive",
	},
	warning: {
		icon: TriangleAlert,
		className:
			"border-warning/40 bg-warning/15 text-warning-foreground [&>svg]:text-warning-foreground",
	},
	info: {
		icon: Info,
		className: "border-info/40 bg-info/15 text-info-foreground [&>svg]:text-info-foreground",
	},
};

const ACTION_CLASS = "font-medium underline underline-offset-2 hover:no-underline";

/** Props for the `SubscriptionAlert` component. */
export interface SubscriptionAlertProps {
	subscription?: SubscriptionAlertData;
	onDismiss?: () => void;
	className?: string;
}

export function SubscriptionAlert({ subscription, onDismiss, className }: SubscriptionAlertProps) {
	const { t, renderedLocale } = useT();
	const alert = deriveSubscriptionAlert(subscription, t, renderedLocale);

	if (!alert) {
		return null;
	}

	const config = VARIANT_CONFIG[alert.variant];
	const Icon = config.icon;

	return (
		<Alert className={cn("relative", config.className, className)}>
			<Icon className="size-4" />
			<AlertDescription className="flex items-center justify-between gap-4 text-inherit">
				<span>
					{alert.message}
					{Boolean(alert.actionUrl && alert.actionLabel) && (
						<>
							{" "}
							{alert.actionUrl?.startsWith("#") ? (
								// An in-app overlay (`#settings/...`): same tab, via the router.
								<Link to={{ hash: alert.actionUrl }} className={ACTION_CLASS}>
									{alert.actionLabel}
								</Link>
							) : (
								<a
									href={alert.actionUrl}
									target="_blank"
									rel="noopener noreferrer"
									className={ACTION_CLASS}
								>
									{alert.actionLabel}
								</a>
							)}
						</>
					)}
				</span>
				{Boolean(onDismiss) && (
					<Button
						type="button"
						variant="ghost"
						size="icon-sm"
						onClick={onDismiss}
						aria-label={t("Dismiss alert")}
					>
						<X />
					</Button>
				)}
			</AlertDescription>
		</Alert>
	);
}
