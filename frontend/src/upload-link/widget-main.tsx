// Entry of the MCP Apps upload widget (`bun run build:widget`): one HTML file
// the backend serves as `ui://engram/upload`. Everything the upload needs is
// inlined, since a host sandbox loads nothing else: the script, the styles
// and the engram_core WASM (bytes handed to the core, never fetched).
import "../main.css";
import wasmBase64 from "virtual:engram-core-wasm";
import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { setApiBase } from "../api/base";
import { setSealWorkerFactory } from "../api/v3-seal-client";
import { setSegmentCoreBytes } from "../lib/engram-core";
import { reportSize } from "./mcp-app";
import { UploadWidget } from "./widget";

/** The backend fills this in per deployment when it serves the resource. */
const API_BASE_PLACEHOLDER = "__ENGRAM_API_BASE__";

const meta = (name: string) =>
	document.querySelector(`meta[name="${name}"]`)?.getAttribute("content") ?? "";

const apiBase = meta("engram-api-base");
if (apiBase && apiBase !== API_BASE_PLACEHOLDER) {
	setApiBase(apiBase);
}
// The store's presigned-URL origin, probed before the token is spent; empty
// when the store does not presign (or the page was served unfilled).
const servedStorage = meta("engram-storage-origin");
const storageOrigin = /^https?:\/\/[^/]+$/u.test(servedStorage) ? servedStorage : "";

// A host's CSP may refuse WebAssembly: the core then reports
// SegmentCoreUnavailable and the widget offers the plain link.
const wasm = Uint8Array.from(atob(wasmBase64), (c) => c.charCodeAt(0));
setSegmentCoreBytes(wasm);
// The seal worker is a separate file the sandbox cannot load; seal on the page.
setSealWorkerFactory(() => null);

reportSize();
createRoot(document.body).render(
	<StrictMode>
		<UploadWidget storageOrigin={storageOrigin} />
	</StrictMode>,
);
