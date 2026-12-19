import { type MouseEvent, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { canReachStorage } from "@/api/attachment-transfer";
import { useT } from "@/i18n/locale-provider";
import { segmentCore } from "@/lib/engram-core";
import { heading } from "@/lib/ui-classes";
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
	/** The store's presigned-URL origin (the served page's meta), probed for
	 *  CORS before the token is spent; "" when the store does not presign. */
	storageOrigin?: string;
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
		<a href={url} target="_blank" rel="noopener noreferrer" onClick={open} className="underline">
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
function UploadWidget({ host: given, loadCore = segmentCore, storageOrigin = "" }: WidgetProps) {
	const { t } = useT();
	const host = useMemo(() => given ?? connectHost(), [given]);
	const [phase, setPhase] = useState<Phase>({ s: "waiting" });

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
			canReachStorage(storageOrigin),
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

	// Before the uploader mounts (it has its own), a file dropped anywhere is
	// taken instead of the frame navigating to it. A layout effect, so the
	// handler is current in the same commit that shows the picker: a passive
	// effect runs later, and a file chosen in between was silently dropped.
	const onDrop = useRef<(files: File[]) => void>(() => undefined);
	useLayoutEffect(() => {
		onDrop.current = (files) => {
			if (phase.s === "ready") {
				start(phase.link, files).catch(() => setPhase({ s: "fallback", link: phase.link }));
			}
		};
	});
	useEffect(() => {
		if (phase.s !== "ready") {
			return;
		}
		const over = (e: globalThis.DragEvent) => e.preventDefault();
		const drop = (e: globalThis.DragEvent) => {
			e.preventDefault();
			onDrop.current(Array.from(e.dataTransfer?.files ?? []));
		};
		window.addEventListener("dragover", over);
		window.addEventListener("drop", drop);
		return () => {
			window.removeEventListener("dragover", over);
			window.removeEventListener("drop", drop);
		};
	}, [phase.s]);

	switch (phase.s) {
		case "uploading":
			return <Uploader session={phase.session} initialFiles={phase.files} />;
		case "waiting":
		case "opening":
			return (
				<main className="mx-auto max-w-xl p-4">
					<p role="status">
						{phase.s === "waiting"
							? t("Waiting for the assistant...")
							: t("Opening your upload link...")}
					</p>
				</main>
			);
		case "unavailable":
			return (
				<main className="mx-auto max-w-xl p-4">
					<h1 className={heading}>{t("Link unavailable")}</h1>
					<p role="alert">
						{t("This link was already used or has expired. Ask the assistant for a new one.")}
					</p>
				</main>
			);
		case "fallback":
			return (
				<main className="mx-auto max-w-xl space-y-4 p-4">
					<p role="alert">
						{t("Uploads cannot run inside this chat. Open the upload page instead.")}
					</p>
					<p>
						<OpenLink host={host} url={phase.link.url} />
					</p>
				</main>
			);
		default:
			return (
				<main className="mx-auto max-w-xl space-y-4 p-4">
					<label className="block cursor-pointer rounded-lg border border-dashed p-6 text-sm">
						{t("Drop files here or choose files")}
						<input
							type="file"
							multiple
							className="mt-2 block w-full"
							onChange={(e) => onDrop.current(Array.from(e.target.files ?? []))}
						/>
					</label>
					<p>
						<OpenLink host={host} url={phase.link.url} />
					</p>
				</main>
			);
	}
}

export { UploadWidget };
