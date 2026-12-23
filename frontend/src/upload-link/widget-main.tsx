// Entry of the MCP Apps upload widget (`bun run build:widget`): one HTML file
// the backend serves as `ui://engram/upload`. Everything the upload needs is
// inlined, since a host sandbox loads nothing else: the script, the styles
// and the engram_core WASM (bytes handed to the core, never fetched).
import "../main.css";
import "./widget.css";
import wasmBase64 from "virtual:engram-core-wasm";
import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { setApiBase } from "../api/base";
import { setSealWorkerFactory } from "../api/v3-seal-client";
import { setSegmentCoreBytes } from "../lib/engram-core";
import { followHostTheme } from "./host-theme";
import { connectHost, reportSize } from "./mcp-app";
import { UploadWidget } from "./widget";

/** The backend fills this in per deployment when it serves the resource. */
const API_BASE_PLACEHOLDER = "__ENGRAM_API_BASE__";

const meta = (name: string) =>
	document.querySelector(`meta[name="${name}"]`)?.getAttribute("content") ?? "";

const apiBase = meta("engram-api-base");
if (apiBase && apiBase !== API_BASE_PLACEHOLDER) {
	setApiBase(apiBase);
}
// The store's presigned bucket root (`https://host/bucket/`), probed before
// the token is spent; empty when the store does not presign (or the page was
// served unfilled).
const servedProbe = meta("engram-storage-probe");
const storageProbe = /^https?:\/\/[^/?#]+\/[^/?#]+\/$/u.test(servedProbe) ? servedProbe : "";

// A host's CSP may refuse WebAssembly: the core then reports
// SegmentCoreUnavailable and the widget offers the plain link.
const wasm = Uint8Array.from(atob(wasmBase64), (c) => c.charCodeAt(0));
setSegmentCoreBytes(wasm);
// The seal worker is a separate file the sandbox cannot load; seal on the page.
setSealWorkerFactory(null);

reportSize();
const host = connectHost(window, followHostTheme().apply);
createRoot(document.body).render(
	<StrictMode>
		<UploadWidget host={host} storageProbe={storageProbe} />
	</StrictMode>,
);
