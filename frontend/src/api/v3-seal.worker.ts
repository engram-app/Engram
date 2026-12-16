// The module Worker that seals format v3 off the UI thread (v3-seal.ts).
// It loads its own copy of the wasm core on the first request.
import { segmentCore } from "../lib/engram-core";
import { serveSeal } from "./v3-seal";

serveSeal(self, segmentCore);
