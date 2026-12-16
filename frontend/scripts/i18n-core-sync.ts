#!/usr/bin/env bun
// Stamp the i18n core's header hashes, then copy the core into other repos.
//   bun scripts/i18n-core-sync.ts                       restamp after editing the core
//   bun scripts/i18n-core-sync.ts --to <dir> [--to <dir>]  also vendor it into <dir>
// <dir> is the other repo's i18n core directory (plugin and marketing: src/i18n/core).
// The workspace's `make i18n-core-sync` passes both. Only this canonical copy is
// ever edited; a vendored copy edited in place fails its own header test.
import { join } from "node:path";
import { syncCore } from "./vendor-core";

syncCore(
	{
		dir: join(import.meta.dir, "..", "src", "i18n", "core"),
		tag: "i18n-core",
		stamped: ["core.ts", "run.ts"],
		extra: ["README.md"],
	},
	process.argv.slice(2),
);
