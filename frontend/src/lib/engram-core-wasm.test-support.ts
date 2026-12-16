// Test support: the engram_core wasm module the tests load, and its golden
// fixtures. The wasm is always the committed src/wasm/engram_core.wasm;
// ENGRAM_CORE_WASM points a local run at another build (a debug build of a
// newer core before CI commits it).
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import process from "node:process";

export const WASM_PATH = resolve(import.meta.dirname, "../wasm/engram_core.wasm");

/** One of engram_core's golden fixtures (native/engram_core/fixtures), read
 *  in place: the vectors the Rust and Elixir tests assert, so no copy drifts. */
export const coreFixture = <T>(name: string): T =>
	JSON.parse(
		readFileSync(
			resolve(import.meta.dirname, "../../../native/engram_core/fixtures", name),
			"utf8",
		),
	) as T;

export const wasmBytes = (): Uint8Array<ArrayBuffer> =>
	new Uint8Array(readFileSync(process.env.ENGRAM_CORE_WASM ?? WASM_PATH));
