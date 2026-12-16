#!/usr/bin/env bun
// Stamp the direct-transfer core's header hash, then copy the core into the plugin.
//   bun scripts/direct-transfer-core-sync.ts             restamp after editing the core
//   bun scripts/direct-transfer-core-sync.ts --to <dir>  also vendor it into <dir>
// <dir> is the plugin's src/direct-transfer-core. The workspace's
// `make direct-transfer-core-sync` passes it. Only this canonical copy is ever
// edited; a vendored copy edited in place fails its own header test.
import { join } from "node:path";
import { syncCore } from "./vendor-core";

syncCore(
	{
		dir: join(import.meta.dir, "..", "src", "api", "direct-transfer-core"),
		tag: "direct-transfer-core",
		stamped: ["core.ts", "segments.ts"],
		extra: ["README.md"],
	},
	process.argv.slice(2),
);
