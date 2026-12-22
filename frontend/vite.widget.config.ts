// The MCP Apps upload widget (spec 2026-12-18 section 6.1): the /upload page's
// components in one self-contained HTML file, priv/static/mcp-app/upload.html,
// which the backend serves as `ui://engram/upload`. A host renders it in a
// sandboxed iframe that loads nothing else, so the entry chunk and its CSS are
// inlined, the engram_core WASM rides in as base64, and every other emitted
// file (lazy chunks such as locale catalogs, the seal worker, fonts) is
// dropped: the widget runs without them (English, sealing on the page, system
// fonts). Built by the release image (Dockerfile) after the app.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import type { Plugin } from "vite";
import { defineConfig } from "vite";

const WASM_ID = "virtual:engram-core-wasm";
const RESOLVED_WASM_ID = `\0${WASM_ID}`;

function engramCoreWasm(): Plugin {
	return {
		name: "engram-core-wasm-base64",
		resolveId: (id) => (id === WASM_ID ? RESOLVED_WASM_ID : undefined),
		load(id) {
			if (id !== RESOLVED_WASM_ID) {
				return;
			}
			const bytes = readFileSync(
				fileURLToPath(new URL("./src/wasm/engram_core.wasm", import.meta.url)),
			);
			return `export default ${JSON.stringify(bytes.toString("base64"))};`;
		},
	};
}

/** Inline the entry script and stylesheets into the HTML and drop the rest.
 *  Fails the build if the entry statically imports another chunk, which a
 *  single file could not load. */
function singleFile(fileName: string): Plugin {
	return {
		name: "engram-single-file",
		enforce: "post",
		generateBundle(_options, bundle) {
			const outputs = Object.values(bundle);
			const html = outputs.find((o) => o.type === "asset" && o.fileName.endsWith(".html"));
			if (html?.type !== "asset") {
				throw new Error("[single-file] no HTML output");
			}
			let source = String(html.source);
			for (const o of outputs) {
				if (o.type === "chunk" && o.isEntry) {
					if (o.imports.length > 0) {
						throw new Error(`[single-file] entry imports chunks: ${o.imports.join(", ")}`);
					}
					const tag = new RegExp(
						`<script[^>]*src="[^"]*${escapeRegExp(o.fileName)}"[^>]*></script>`,
					);
					if (!tag.test(source)) {
						throw new Error(`[single-file] no script tag for ${o.fileName}`);
					}
					// `</script` inside the code would end the element early.
					const code = o.code.replace(/<\/script/giu, "<\\/script");
					source = source.replace(tag, () => `<script type="module">${code}</script>`);
				} else if (o.type === "asset" && o.fileName.endsWith(".css")) {
					const tag = new RegExp(`<link[^>]*href="[^"]*${escapeRegExp(o.fileName)}"[^>]*>`);
					// The widget uses the host's system font, and the font files are
					// dropped below, so their rules would only request dead URLs.
					const css = String(o.source)
						.replace(/@font-face\s*\{[^}]*\}/gu, "")
						.replace(/<\/style/giu, "<\\/style");
					source = source.replace(tag, () => `<style>${css}</style>`);
				}
			}
			for (const key of Object.keys(bundle)) {
				delete bundle[key];
			}
			this.emitFile({ type: "asset", fileName, source });
		},
	};
}

function escapeRegExp(s: string): string {
	return s.replace(/[.*+?^${}()|[\]\\]/gu, "\\$&");
}

export default defineConfig({
	plugins: [react(), tailwindcss(), engramCoreWasm(), singleFile("upload.html")],
	resolve: {
		alias: {
			"@": fileURLToPath(new URL("./src", import.meta.url)),
		},
	},
	base: "./",
	worker: { format: "es" },
	build: {
		outDir: "../priv/static/mcp-app",
		emptyOutDir: true,
		sourcemap: false,
		modulePreload: false,
		rolldownOptions: {
			input: fileURLToPath(new URL("./src/upload-link/widget.html", import.meta.url)),
		},
	},
});
