import { useEffect, useState } from "react";
import { useT } from "@/i18n/locale-provider";
import { heading } from "@/lib/ui-classes";
import { wireLinkSession } from "./link-session";
import { type LinkSession, redeemFromLocation } from "./redeem";
import { Uploader } from "./uploader";

type Load =
	| { status: "loading" }
	| { status: "unavailable" }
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
				setLoad({ status: "unavailable" });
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

function UploadPage() {
	const { t } = useT();
	const load = useLinkSession();

	if (load.status === "loading") {
		return (
			<main className="mx-auto max-w-xl p-6">
				<p role="status">{t("Opening your upload link...")}</p>
			</main>
		);
	}
	if (load.status === "unavailable") {
		return (
			<main className="mx-auto max-w-xl p-6">
				<h1 className={heading}>{t("Link unavailable")}</h1>
				<p role="alert">
					{t("This link was already used or has expired. Ask the assistant for a new one.")}
				</p>
			</main>
		);
	}
	return <Uploader session={load.session} />;
}

export default UploadPage;
