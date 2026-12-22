import { type MouseEvent, useEffect, useMemo, useState } from "react";
import { canReachStorage } from "@/api/attachment-transfer";
import { useWindowFileDrop } from "@/hooks/use-window-file-drop";
import { useT } from "@/i18n/locale-provider";
import { segmentCore } from "@/lib/engram-core";
import { formatBytes } from "@/viewer/attachment-preview";
import { ChatBox, ChatPicker } from "./chat-parts";
import { nearLimit } from "./link-facts";
import { wireLinkSession } from "./link-session";
import { connectHost, type HostBridge, type HostLink } from "./mcp-app";
import { type LinkSession, redeem } from "./redeem";
import { Uploader } from "./uploader";

type Phase =
	| { s: "waiting" }
	| { s: "unavailable" }
	| { s: "ready"; link: HostLink }
	| { s: "opening"; link: HostLink }
	| { s: "fallback"; link: HostLink }
	| { s: "uploading"; session: LinkSession; files: File[] };

interface WidgetProps {
	/** Test seam: the host connection. */
	host?: HostBridge;
	/** Test seam: loads the engram_core WASM (rejects when it cannot run). */
	loadCore?: () => Promise<unknown>;
	/** The store's presigned bucket root (the served page's meta), probed for
	 *  CORS before the token is spent; "" when the store does not presign. */
	storageProbe?: string;
}

/** The plain /upload link. Hosts often block navigation from their sandbox,
 *  so it asks the host first (`ui/open-link`) and opens a window otherwise. */
function OpenLink({ host, url }: { host: HostBridge; url: string }) {
	const { t } = useT();
	const open = (e: MouseEvent<HTMLAnchorElement>) => {
		e.preventDefault();
		host.openLink(url).catch(() => window.open(url, "_blank", "noopener,noreferrer"));
	};
	return (
		<a
			href={url}
			target="_blank"
			rel="noopener noreferrer"
			onClick={open}
			className="inline-flex items-center self-center rounded px-2 text-muted-foreground text-xs underline underline-offset-4 outline-none hover:text-foreground focus-visible:ring-3 focus-visible:ring-ring/50 pointer-coarse:-my-1.5 pointer-coarse:min-h-11"
		>
			{t("Open upload page")}
		</a>
	);
}

/** The /upload page inside an MCP Apps host (spec 2026-12-18 section 6): the
 *  same uploader, its token from the host's tool result, redeemed on the
 *  first file. Everything checkable is checked before the token is spent
 *  (WASM blocked by the host CSP, the store's CORS or the host's
 *  `connect-src` for part PUTs, the API's CORS preflight, which fails before
 *  the redeem is sent), so each of those leaves the plain link, which still
 *  works. A redeemed token cannot fall back: the link is then spent. */
function UploadWidget({ host: given, loadCore = segmentCore, storageProbe = "" }: WidgetProps) {
	const { t, tn } = useT();
	const host = useMemo(() => given ?? connectHost(), [given]);
	const [phase, setPhase] = useState<Phase>({ s: "waiting" });
	// Kept here so the uploader that replaces the picker starts in the same mode.
	const [single, setSingle] = useState(false);

	useEffect(() => {
		let live = true;
		host.link.then((link) => {
			if (live) {
				setPhase(link ? { s: "ready", link } : { s: "unavailable" });
			}
		});
		return () => {
			live = false;
		};
	}, [host]);

	async function start(link: HostLink, files: File[]) {
		if (files.length === 0) {
			return;
		}
		setPhase({ s: "opening", link });
		const ready = await Promise.all([
			loadCore().then(
				() => true,
				() => false,
			),
			canReachStorage(storageProbe),
		]);
		if (!ready.every(Boolean)) {
			setPhase({ s: "fallback", link });
			return;
		}
		const r = await redeem(link.token);
		if (!r.ok) {
			setPhase(r.reason === "network" ? { s: "fallback", link } : { s: "unavailable" });
			return;
		}
		wireLinkSession(r.session);
		setPhase({ s: "uploading", session: r.session, files });
	}

	// Until the uploader mounts (it has its own).
	const { dragging, take } = useWindowFileDrop((files) => {
		if (phase.s === "ready") {
			start(phase.link, files).catch(() => setPhase({ s: "fallback", link: phase.link }));
		}
	}, phase.s === "ready");

	switch (phase.s) {
		case "uploading":
			return (
				<ChatBox title={t("Upload files to Engram")}>
					<Uploader
						session={phase.session}
						initialFiles={phase.files}
						initialSingle={single}
						compact
					/>
				</ChatBox>
			);
		case "waiting":
		case "opening":
			return (
				<ChatBox title={t("Upload files to Engram")}>
					<p role="status" className="text-muted-foreground">
						{phase.s === "waiting"
							? t("Waiting for the assistant...")
							: t("Opening your upload link...")}
					</p>
				</ChatBox>
			);
		case "unavailable":
			return (
				<ChatBox title={t("Link unavailable")}>
					<p role="alert" className="text-foreground">
						{t("This link was already used or has expired. Ask the assistant for a new one.")}
					</p>
				</ChatBox>
			);
		case "fallback":
			return (
				<ChatBox title={t("Upload files to Engram")}>
					<p role="alert" className="text-foreground">
						{t("Uploads can't run in this chat.")}
					</p>
					<OpenLink host={host} url={phase.link.url} />
				</ChatBox>
			);
		default: {
			const { folder, maxFiles, maxBytes, url } = phase.link;
			return (
				<ChatBox title={t("Upload files to Engram")}>
					<ChatPicker
						zone
						dragging={dragging}
						folder={folder}
						limits={
							maxFiles === undefined ||
							maxBytes === undefined ||
							!nearLimit(maxFiles, maxBytes, maxBytes)
								? null
								: t("{files} and {bytes} left", {
										files: tn({ one: "{count} file", other: "{count} files" }, maxFiles),
										bytes: formatBytes(maxBytes),
									})
						}
						single={single}
						onSingle={() => setSingle(true)}
						onFiles={take}
					/>
					<OpenLink host={host} url={url} />
				</ChatBox>
			);
		}
	}
}

export { UploadWidget };
