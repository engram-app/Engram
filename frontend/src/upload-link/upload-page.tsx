import { useEffect, useState } from "react";
import { useT } from "@/i18n/locale-provider";
import { destructiveAlert } from "@/lib/ui-classes";
import { cn } from "@/lib/utils";
import AuthPanel from "../layout/auth-panel";
import AuthShell from "../layout/auth-shell";
import { wireLinkSession } from "./link-session";
import { type LinkSession, type RedeemFailure, redeemFromLocation } from "./redeem";
import { UploadHeader, UploadSkeleton } from "./upload-parts";
import { Uploader } from "./uploader";

type Load =
	| { status: "loading" }
	| { status: "failed"; reason: RedeemFailure }
	| { status: "ready"; session: LinkSession };

/** Wire the shared upload modules to this link's session. */
function useLinkSession(): Load {
	const [load, setLoad] = useState<Load>({ status: "loading" });
	useEffect(() => {
		let live = true;
		redeemFromLocation().then((r) => {
			if (!live) {
				return;
			}
			if (!r.ok) {
				setLoad({ status: "failed", reason: r.reason });
				return;
			}
			wireLinkSession(r.session);
			setLoad({ status: "ready", session: r.session });
		});
		return () => {
			live = false;
		};
	}, []);
	return load;
}

/** In the OAuth consent screen's shell and card: a user sees that screen
 *  minutes before this one. */
function UploadPage() {
	const { t } = useT();
	const load = useLinkSession();

	return (
		<AuthShell>
			{/* The consent card's layout: only the file list shrinks and scrolls. */}
			<AuthPanel scroll={false} className="gap-4 overflow-y-auto">
				{load.status === "loading" ? (
					<UploadSkeleton label={t("Opening your upload link...")} />
				) : load.status === "failed" ? (
					<>
						<UploadHeader
							title={
								load.reason === "unavailable" ? t("Link unavailable") : t("Can't reach Engram")
							}
						/>
						<p role="alert" className={cn(destructiveAlert, "text-foreground")}>
							{load.reason === "busy"
								? t("Too many tries. Wait a minute and reload.")
								: load.reason === "network"
									? t("Check your connection, then open the link again.")
									: t(
											"This link was already used or has expired. Ask the assistant for a new one.",
										)}
						</p>
					</>
				) : (
					<Uploader session={load.session} />
				)}
			</AuthPanel>
		</AuthShell>
	);
}

export default UploadPage;
