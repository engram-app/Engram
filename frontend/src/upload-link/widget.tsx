import { type MouseEvent, type ReactNode, useEffect, useMemo, useState } from "react";
import { canReachStorage } from "@/api/attachment-transfer";
import { Button } from "@/components/ui/button";
import { useWindowFileDrop } from "@/hooks/use-window-file-drop";
import { useT } from "@/i18n/locale-provider";
import { segmentCore } from "@/lib/engram-core";
import { destructiveAlert } from "@/lib/ui-classes";
import { cn } from "@/lib/utils";
import { formatBytes } from "@/viewer/attachment-preview";
import { Destination } from "./destination";
import { linkExpiry, nearLimit } from "./link-facts";
import { wireLinkSession } from "./link-session";
import { connectHost, type HostBridge, type HostLink } from "./mcp-app";
import { type LinkSession, redeem } from "./redeem";
import { FilePicker, UploadHeader, UploadSkeleton } from "./upload-parts";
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
function OpenLink({ host, url, main }: { host: HostBridge; url: string; main?: boolean }) {
	const { t } = useT();
	const open = (e: MouseEvent<HTMLAnchorElement>) => {
		e.preventDefault();
		host.openLink(url).catch(() => window.open(url, "_blank", "noopener,noreferrer"));
	};
	return (
		<Button asChild variant={main ? "default" : "outline"} className="flex-1">
			<a href={url} target="_blank" rel="noopener noreferrer" onClick={open}>
				{t("Open upload page")}
			</a>
		</Button>
	);
}

/** The box's content. The host draws the border around it (`prefersBorder`). */
function Box({ children }: { children: ReactNode }) {
	return <main className="flex flex-col gap-3 p-4">{children}</main>;
}

function Problem({ children }: { children: ReactNode }) {
	return (
		<p role="alert" className={cn(destructiveAlert, "p-3 text-foreground")}>
			{children}
		</p>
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
				<Box>
					<Uploader
						session={phase.session}
						initialFiles={phase.files}
						initialSingle={single}
						compact
					/>
				</Box>
			);
		case "waiting":
		case "opening":
			return (
				<Box>
					<UploadSkeleton
						compact
						label={
							phase.s === "waiting"
								? t("Waiting for the assistant...")
								: t("Opening your upload link...")
						}
					/>
				</Box>
			);
		case "unavailable":
			return (
				<Box>
					<UploadHeader compact title={t("Link unavailable")} />
					<Problem>
						{t("This link was already used or has expired. Ask the assistant for a new one.")}
					</Problem>
				</Box>
			);
		case "fallback":
			return (
				<Box>
					<UploadHeader compact title={t("Upload files to Engram")} />
					<Problem>
						{t("Uploads cannot run inside this chat. Open the upload page instead.")}
					</Problem>
					<footer className="flex">
						<OpenLink host={host} url={phase.link.url} main />
					</footer>
				</Box>
			);
		default: {
			const { folder, maxFiles, maxBytes, expiresAt, url } = phase.link;
			return (
				<Box>
					<UploadHeader
						compact
						title={maxFiles === 1 ? t("Upload a file to") : t("Upload files to")}
					>
						{folder === undefined ? null : <Destination folder={folder} compact />}
						{expiresAt ? (
							<p className="text-muted-foreground text-sm">
								{t("This link works until {when}.", { when: linkExpiry(expiresAt) })}
							</p>
						) : null}
					</UploadHeader>
					<FilePicker
						zone
						compact
						dragging={dragging}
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
						label={t("Choose files")}
						single={single}
						onSingle={() => setSingle(true)}
						onFiles={take}
						before={<OpenLink host={host} url={url} />}
					/>
				</Box>
			);
		}
	}
}

export { UploadWidget };
