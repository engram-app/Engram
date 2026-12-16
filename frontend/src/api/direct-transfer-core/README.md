# direct-transfer core

The decision rules of the direct-to-storage attachment protocol, shared by two clients: the web app (`engram-app/Engram`, `frontend/src/api/direct-transfer-core/`, the canonical copy) and the Obsidian plugin (`engram-app/Engram-obsidian`, `src/direct-transfer-core/`).

- `core.ts`: which whole-response failure falls back to the server route (`fallbackWorthy`), which per-file answer does (`itemFallback`), a per-file refusal's parts (`itemRefusal`, one 402 parsing), what a start, complete or download-target answer means (`startVerdict`, `completeVerdict`, `targetVerdict`), the superseded rule both upload routes share (`superseded`), the 64 MiB batch bound (`nextBatch`), and the retry counts and server error codes they read.
- `segments.ts`: attachment content formats v2 and v3 on a client: sealing (v3's two passes: `sealedLensV3`, then `sealPartV3` per planned part, and `digestV3` over pass 2's segment hashes), opening a stored file through engram_core's reader (`openStored`, `readSegments`, one ranged GET per run of adjacent v3 segments), the plaintext digest. AES-GCM runs in WebCrypto; every format rule comes from engram_core's wasm build behind the `SegmentCore` interface, which each client implements over its own module (the web app: `src/lib/engram-core.ts`). It never reads a codec byte or computes a v3 length or offset.
- Each client keeps its own I/O (the web app's `fetch`, the plugin's `requestUrl`) and its own error types, and asks the core what an answer means.

## Editing

Edit only the canonical copy, in the backend repo. Then, from the workspace root:

```
make direct-transfer-core-sync
```

That restamps both header hashes and copies the core into the plugin worktree. Commit the result in both repos. A copy edited in place fails that repo's `core-header` test. The plugin's nightly drift check compares its copy against the backend's `main`, and fails when they differ.

## Rules the core keeps

- **Pure and dependency-free.** No imports from outside this directory, no I/O, no Node or DOM (`segments.ts` uses WebCrypto and a message-channel yield, both present in every client runtime), no lookbehind (Obsidian's lint bans it). Both repos lint these files with their own Biome config, so they must pass both.
- **A server contract change lands here once.** A new error code or answer goes in `CODES` and the verdict that reads it, with a row in `core.test.ts`; both clients pick it up from the sync.
- **Only `404 upload_superseded` is done without a row.** The server sends it only for a session that committed and whose row a later write replaced (`Engram.Attachments.Uploads.replayed/3`), on both the direct and the server parts route. Every other 404 stored nothing, so the file still needs a home.
- **Never fall back once storage assembled the file.** An assembled complete refused during a key rotation retries; its bytes are already in storage.
