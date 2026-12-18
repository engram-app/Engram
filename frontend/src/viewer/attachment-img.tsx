import { useEffect, useState } from "react";
import { useT } from "@/i18n/locale-provider";
import { fetchAttachmentBlob } from "../api/attachment-transfer";
import { ApiError, isNotFound } from "../api/client";

// 'missing' only for a real 404; a transient 5xx/network failure must NOT claim
// the file is missing (the file exists, storage is just unreachable).
type LoadError = "missing" | "failed";

export default function AttachmentImg({ path, alt }: { path: string; alt?: string }) {
	const { t } = useT();
	const [src, setSrc] = useState<string | null>(null);
	const [error, setError] = useState<LoadError | null>(null);

	useEffect(() => {
		let revoke: string | null = null;
		let cancelled = false;
		// Aborting stops a verify_pending retry wait once the image unmounts.
		const abort = new AbortController();
		fetchAttachmentBlob(path, { signal: abort.signal })
			.then((blob) => {
				if (cancelled) {
					return;
				}
				const url = URL.createObjectURL(blob);
				revoke = url;
				setSrc(url);
			})
			.catch((err) => {
				if (cancelled) {
					return;
				}
				// A non-ApiError is a bug (e.g. createObjectURL), not a load failure.
				if (!(err instanceof ApiError)) {
					// See attachment-page: the path is the user's folder structure.
					console.error("attachment image load failed", err);
				}
				setError(isNotFound(err) ? "missing" : "failed");
			});
		return () => {
			cancelled = true;
			abort.abort();
			if (revoke) {
				URL.revokeObjectURL(revoke);
			}
		};
	}, [path]);

	if (error) {
		return (
			<span className="inline-flex items-center gap-1 rounded bg-destructive/10 px-1.5 py-0.5 text-destructive text-xs">
				{error === "missing"
					? t("Missing attachment: {path}", { path })
					: t("Couldn't load {path} (temporarily unavailable)", { path })}
			</span>
		);
	}
	if (!src) {
		return <span className="text-muted-foreground text-xs">{t("Loading {path}…", { path })}</span>;
	}
	return <img src={src} alt={alt ?? path} className="my-2 max-w-full rounded" />;
}
