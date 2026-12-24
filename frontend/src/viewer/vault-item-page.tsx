import { lazy, Suspense } from "react";
import { useParams } from "react-router";
import { whenLoaded } from "@/lib/when-loaded";
import { useAttachments, useIsNote, useTreeIsOld } from "../api/queries";
import LoadingPane from "./loading-pane";
import { NotePage } from "./note-chunks";

// Both viewers are heavy (NotePage pulls remark/CodeMirror; AttachmentPage pulls
// pdf.js on demand) — load whichever the route resolves to.
const AttachmentPage = lazy(() => whenLoaded(import("./attachment-page")));

// Resolver behind the unified /v/:slug/:itemId route. Notes and attachments share one
// URL shape (like Obsidian, where everything is a vault item) — decide which
// viewer to mount by checking the loaded attachments list. The tree sidebar
// keeps that list warm, so in-app navigation resolves instantly; a cold
// deep-link to an attachment briefly renders NotePage until the list lands,
// then re-resolves (the common case — a note — is never delayed).
export default function VaultItemPage() {
	const { itemId: id } = useParams();
	const { data: attachments, isLoading, isError } = useAttachments();
	const listIsOld = useTreeIsOld();
	const isAttachment = attachments?.some((a) => a.id === id) ?? false;
	// Last visit's list says what an item is, not that one is missing.
	const waiting = !isAttachment && (attachments ? listIsOld && !isError : isLoading);
	const isNote = useIsNote(id, { enabled: waiting });

	// Until the attachments list has loaded we can't tell a note id from an
	// attachment id, so wait — don't guess "note" and mount NotePage, which would
	// fire a doomed GET /notes/:id for an attachment id and flash a 404 error on a
	// valid attachment deep-link. The list is warm from the sidebar on in-app nav,
	// so this only briefly gates a cold deep-link / hard refresh, and a note opens
	// as soon as its own request answers. (If the list
	// outright failed, `attachments` is undefined → we fall through to NotePage,
	// the common case — an accepted degradation since a failed list already breaks
	// the sidebar.)
	if (waiting && !isNote) {
		return <LoadingPane />;
	}

	return (
		<Suspense fallback={<LoadingPane />}>
			{isAttachment ? <AttachmentPage /> : <NotePage />}
		</Suspense>
	);
}
