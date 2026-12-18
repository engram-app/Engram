// Standard base64 (RFC 4648 section 4, padded) for binary payloads the API
// carries as JSON strings: CRDT frames and direct attachment keys and digests.
// One copy for the app; base64url (JWT segments) is a different alphabet.

/** Bytes as standard base64. */
export function toB64(bytes: Uint8Array): string {
	return btoa(Array.from(bytes, (b) => String.fromCharCode(b)).join(""));
}

/** Standard base64 as bytes. Throws on text that is not base64. */
export function fromB64(text: string): Uint8Array<ArrayBuffer> {
	return Uint8Array.from(atob(text), (c) => c.charCodeAt(0));
}
