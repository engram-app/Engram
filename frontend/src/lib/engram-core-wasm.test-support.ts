// Test support: the engram_core wasm module the tests load. Always the
// committed src/wasm/engram_core.wasm; ENGRAM_CORE_WASM points a local run at
// another build (a debug build of a newer core before CI commits it).
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import process from "node:process";

export const WASM_PATH = resolve(import.meta.dirname, "../wasm/engram_core.wasm");

export const wasmBytes = (): Uint8Array<ArrayBuffer> =>
	new Uint8Array(readFileSync(process.env.ENGRAM_CORE_WASM ?? WASM_PATH));
