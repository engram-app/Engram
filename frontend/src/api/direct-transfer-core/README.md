# direct-transfer core

The decision rules of the direct-to-storage attachment protocol, shared by two clients: the web app (`engram-app/Engram`, `frontend/src/api/direct-transfer-core/`, the canonical copy) and the Obsidian plugin (`engram-app/Engram-obsidian`, `src/direct-transfer-core/`).

- `core.ts`: which whole-response failure falls back to the server route (`fallbackWorthy`), which per-file answer does (`itemFallback`), a per-file refusal's parts (`itemRefusal`, one 402 parsing), what a start, complete or download-target answer means (`startVerdict`, `completeVerdict`, `targetVerdict`), the superseded rule both upload routes share (`superseded`), the 64 MiB batch bound (`nextBatch`), and the retry counts and server error codes they read.
- Each client keeps its own I/O (the web app's `fetch`, the plugin's `requestUrl`) and its own error types, and asks the core what an answer means.

## Editing

Edit only the canonical copy, in the backend repo. Then, from the workspace root:

```
make direct-transfer-core-sync
```

That restamps the header hash and copies the core into the plugin worktree. Commit the result in both repos. A copy edited in place fails that repo's `core-header` test. The plugin's nightly drift check compares its copy against the backend's `main`, and fails when they differ.

## Rules the core keeps

- **Pure and dependency-free.** No imports, no I/O, no Node or DOM, no lookbehind (Obsidian's lint bans it). Both repos lint this file with their own Biome config, so it must pass both.
- **A server contract change lands here once.** A new error code or answer goes in `CODES` and the verdict that reads it, with a row in `core.test.ts`; both clients pick it up from the sync.
- **Only `404 upload_superseded` is done without a row.** The server sends it only for a session that committed and whose row a later write replaced (`Engram.Attachments.Uploads.replayed/3`), on both the direct and the server parts route. Every other 404 stored nothing, so the file still needs a home.
- **Never fall back once storage assembled the file.** An assembled complete refused during a key rotation retries; its bytes are already in storage.
