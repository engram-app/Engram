/** Hands a blob to the browser's download manager as `filename`. */
export function saveBlob(blob: Blob, filename: string) {
	const href = URL.createObjectURL(blob);
	saveUrl(href, filename);
	// After the click has handed the blob over.
	setTimeout(() => URL.revokeObjectURL(href), 0);
}

export function saveUrl(href: string, filename: string) {
	const a = document.createElement("a");
	a.href = href;
	a.download = filename;
	a.click();
}
