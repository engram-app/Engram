# MCP attachment import on every MCP client (design spec)

_2026-12-18. Spec only, no production code. Issue engram-app/Engram#3082,
layers 1 to 3 of the agreed split (the issue's last comment is
authoritative). Layer 4 (REST and presigned uploads for shell agents) stays
in the MCP direct uploads spec, branch `docs/mcp-direct-uploads-spec` @ 071b7ad0f (its interface is final),
`docs/superpowers/specs/2026-12-18-mcp-direct-uploads.md` ("the staged
spec"). Builds on the direct-to-S3 spec
(`docs/superpowers/specs/2026-12-09-direct-s3-attachments.md`, "the direct
spec") and format v3 (`docs/superpowers/specs/2026-12-16-attachments-v3-compression.md`).
Everything not restated here is unchanged from them._

## 1. Goal and decision record

Goal: a user talking to any MCP client (Claude web, desktop, mobile,
ChatGPT, VS Code, Cursor, anything else) can get files into their vault
without a shell, a REST client or a token copy. Three layers, each a
fallback for the one above it:

| Layer | Clients | How the bytes arrive | Sealed by |
|---|---|---|---|
| L1 upload link | every client, every device | a tool returns a one-time link to an `app.engram.page` page; the user opens it and drops files | the browser (client-sealed direct v3, as the web app today) |
| L2 MCP Apps widget | hosts that render `ui://` resources | the same page, inline in the chat | the iframe (same code) |
| L3 `openai/fileParams` | ChatGPT | ChatGPT hands the server a `download_url` per file; the server pulls it | the worker (`SealAttachment`, staged spec) or the server route for small files |

| # | Decision | Section |
|---|---|---|
| D1 | **One scope primitive, `Engram.Attachments.UploadLinks`.** A link row holds vault, destination folder prefix, max total bytes, max file count, expiry, the issuing credential, and live counters. L1 and L2 redeem it from a browser; L3 creates one of kind `import` as the authorization envelope of a pull. Every layer's upload goes through the same scope check inside `Direct.start/4`. | 4 |
| D2 | **Two secrets, never the OAuth token.** The link token (in the URL fragment, maybe in a chat transcript) is single-use: redeeming it once returns a session token that lives only in the page's memory. A leaked link is dead after the first open. | 4.3 |
| D3 | **The session token reaches exactly four routes**: direct `start`, `part-urls`, `complete`, and the write-only `POST /logs` (#3120). It resolves only on routes that declare `token_surface: :upload_link`; every other route answers 401 for it. | 4.4 |
| D4 | **No new crypto and no DEK in the browser.** L1 and L2 reuse the existing client-sealed flow: the browser generates the per-file key, seals, PUTs to S3; the server wraps the key under the vault DEK at start, as today (`direct.ex:363, 719`). Nothing plaintext reaches S3. | 5 |
| D5 | **Link uploads never overwrite.** A path that already holds a live attachment is refused `exists`; the page renames to `name (1).ext` and retries. A leaked link can add files, never replace or read them. | 4.5 |
| D6 | **L2 is the L1 page in a different shell**, one Vite entry built twice (page and single-file widget). The widget's CORS origins are honoured only on the four link routes, never API-wide. If the host blocks WebAssembly or the CORS preflight fails, the widget shows the L1 link. | 6 |
| D7 | **L3 pulls in an Oban job through the existing SSRF guard** (`Engram.Http.SsrfGuard`, https, port 443, public addresses, IP pinning), with a host allowlist on top, no off-list redirects, a streamed size cap, and `download_url` stored only encrypted. Files up to `BodyLimits.max_bytes` take the server route; larger ones a staged session sealed by `SealAttachment`, on the staged spec's final interface (071b7ad0f). L3 is off wherever staged uploads are off, self-host included. | 7 |
| D8 | **Plan caps re-checked on every file, server side,** by the code that already enforces them (`Direct.start/4` gates and `capacity/2`; `Uploads` and `Attachments.upsert_attachment/3` for L3), after the text-only and attachments-enabled gates move from the controllers into those functions (today they are controller-only, so a worker caller would skip them). The link's own limits only narrow them. | 8.6 |
| D9 | **Three default-off flags, one per layer**, each flipped by a flags PR with a pre-built revert PR. | 10 |

What this is not: zero-click import on claude.ai (needs a Connectors
Directory listing and Anthropic's file-transfer beta; a separate product
decision, issue body), and not a change to the sealed format, the reader or
the shell-agent paths.

## 2. Facts this rests on

| # | Fact | Source |
|---|---|---|
| F1 | `get_attachment_upload_target` tells the agent to upload over REST with its own bearer token; it reads `Billing.cap(user, :max_file_bytes)` and `Billing.attachments_all_types?/1` and offers the parts protocol when `Storage.adapter().multipart?()`. A chat-only client (no shell) cannot follow it. | `lib/engram/mcp/handlers.ex:743-812`, tool def `lib/engram/mcp/tools.ex:1509-1549` |
| F2 | Tool annotations decide write gates: a non-read-only tool is a vault write, so read-only grants and read-only vaults are refused it. | `tools.ex:96-142` (`@annotations`, `writes_vault?/1`) |
| F3 | An OAuth access token resolves only on routes with `private: %{token_surface: :mcp}`; the surface is read from the route before pipelines run. | `lib/engram_web/plugs/auth.ex:97-109`, `lib/engram/auth/token_resolver.ex:23-52` |
| F4 | The direct routes (`/attachment-uploads/direct`, `/complete`, `/:id/part-urls`) run under `:require_session_allow_plugin` (`RequireSession` with API keys and device tokens allowed) and refuse OAuth grants; `Direct.advertised?/1` is false for any credential with `scope` or `gid` claims. `download-targets` shares that pipeline in its own scope. | `lib/engram_web/router.ex:101-103, 814-841`, `lib/engram_web/plugs/require_session.ex:51-64`, `lib/engram/attachments/direct.ex:161-171` |
| F5 | The client generates the per-file key and sends it in `start` (`file_key`); the server checks it and wraps it under the vault DEK. The browser never holds the DEK. | `direct.ex:181, 356-375, 719-738`; `frontend/src/api/attachment-transfer.ts:629` |
| F6 | `Direct.start/4` already runs per file: path, mime, executable blocklist, `allow_mime` (text-only plan gate), plan size cap, quota net of the replaced row, the v3 hourly budget, the open-session cap (200), idempotent retry by `client_upload_id`, at most 50 files per call (`@max_files`), URLs valid 600 s. The controller passes `allow_mime` from `AttachmentsController.text_only?/1`. | `direct.ex:66-79, 186-236, 491`; `lib/engram_web/controllers/attachment_direct_controller.ex:75-89, 322-326` |
| F7 | The web client's direct upload is `directUpload(file, path, opts)`; it reads write formats from `server-features` (normally fed by the socket), its auth from `setTokenGetter`, and `X-Vault-ID` from `getActiveVaultId()`. Both v2 and v3 sealing need the engram_core WASM (`SegmentCore`); `setSegmentCoreBytes` loads it from inline bytes, `SegmentCoreUnavailable` reports failure. | `attachment-transfer.ts:876-895`, `frontend/src/api/client.ts:11, 190-206, 360`, `frontend/src/api/server-features.ts:35-50`, `frontend/src/lib/engram-core.ts:253-270`, `frontend/src/api/direct-transfer-core/README.md` |
| F8 | Single-use secrets already have one shape: 256-bit random, URL-safe, `Engram.Crypto.sha256_hex` at rest, `FOR UPDATE` redeem with `used_at` and `expires_at > now`, `skip_tenant_check` lookup by hash. | `lib/engram/accounts/password_reset.ex:1-110`, `lib/engram/invites.ex:120`, `lib/engram/auth/device_flow.ex:534` |
| F9 | `Engram.Http.SsrfGuard.resolve/2`: https only, port 443 only, no userinfo, no fragment, every resolved address public (any private answer refuses the name), 1 s DNS deadline, returns an IP-pinned URL plus the hostname for SNI. Redirects and body caps are the caller's job. `Cimd.HttpFetcher` is the pinned Mint fetch (no pool, one connection per attempt, buffered 64 KiB cap). | `lib/engram/http/ssrf_guard.ex:8-41, 157-186, 302-316`, `lib/engram/oauth/cimd/http_fetcher.ex:1-75` |
| F10 | API CORS echoes an allowlisted Origin (`:cors_origin`, from `ENGRAM_SAAS_FRONTEND_ORIGINS` plus Phoenix hosts) and sends no `allow-credentials`; it already varies by path (`cacheable_path?`). `McpOriginGuard` has an exact-or-`https://*.domain` matcher for `MCP_GATEWAY_ORIGINS`. | `lib/engram_web/plugs/cors.ex:90-118`, `config/runtime.exs:1245-1261`, `lib/engram_web/plugs/mcp_origin_guard.ex:74-93`, `engram-infra main/envs/prod/ecs.tf:784-789` |
| F11 | Bucket CORS comes from the shared module: `allowed_origins = var.web_origins + obsidian origins`, methods GET/PUT/HEAD, headers `x-amz-checksum-sha256`, `content-type`, `range`, max age 600; prod `web_origins = ["https://app.engram.page"]`. The module also carries a bucket policy (TLS-only, presigned age on object keys). | `engram-infra` @045b439d `modules/attachments_bucket/main.tf:134-160`, `main/envs/prod/s3.tf:45-49` |
| F12 | MCP resources today: one template `engram://{vault}/{+path}`, `resources/list` and `resources/read` dispatched in `McpController`; capabilities advertise `resources` without subscribe. Tool errors carry codes under `_meta["engram.page/error_code"]`. | `lib/engram/mcp/resources.ex:1-33`, `lib/engram_web/controllers/mcp_controller.ex:29-44, 716-752`, `lib/engram/mcp/tool_error.ex:9-34` |
| F13 | `filter_parameters` already drops `token`, `code`, `authorization`, `file_key` from logged params (recursive on key). `download_url` is not in it. | `config/config.exs:609-623` |
| F14 | A plug that gates on `request_path` silently skips MCP (every tool is `POST /api/mcp`). Limits belong in the domain function all callers share. | `docs/context/mcp-bypasses-path-shaped-plugs.md` |
| F15 | Plan keys for attachments: `:max_file_bytes` and `:attachment_bytes_cap`. | `lib/engram/billing.ex:191, 262, 550` |
| F16 | MCP Apps (`io.modelcontextprotocol/ui`, spec 2026-01-26): the tool declares `_meta.ui.resourceUri: "ui://..."`; `resources/read` returns `mimeType: "text/html;profile=mcp-app"` with `_meta.ui.csp.{connectDomains, resourceDomains}`; a tool result's `_meta` goes to the view and is not meant for model context. Per-host behaviour is **not verified**; section 6.5 tests it. | `modelcontextprotocol/ext-apps` `specification/2026-01-26/apps.mdx` (via search, 2026-12-18) |
| F17 | The exact shape of `openai/fileParams` arguments (beyond `download_url` and `file_id`) and the host of `download_url` are **not verified** from public docs. | section 7.1 makes them a probe before code |

## 3. Overview

```
L1/L2                                     Phoenix                          S3
 agent: create_upload_link(folder) -----> mint link row (hash only)
 <-- {url: app.engram.page/upload#<link token>, expires_at}  (+ _meta token for L2)
 user opens page / widget renders
 page: POST /api/upload-links/redeem {token} --> FOR UPDATE, single use,
 <-- {session_token, vault, folder, limits, formats, part_size}
 page: directUpload() with Bearer <session token>, X-Vault-ID
   POST /attachment-uploads/direct ------> scope check + reserve, then Direct.start/4
   PUT sealed parts ------------------------------------------------> presigned
   POST /attachment-uploads/complete ----> Direct.complete/3 (unchanged)

L3 (ChatGPT)
 ChatGPT: import_chat_files(files: [{download_url, file_id, ...}], folder)
   -> link row kind=import, sources sealed under the user's DEK, job enqueued
 ImportRemoteAttachments job: SsrfGuard + allowlist -> pinned stream ->
   <= 11 MB: Attachments.upsert_attachment/3 (server route, server-sealed)
   >  11 MB: staged session parts -> complete -> SealAttachment (staged spec)
 ChatGPT re-calls the tool with the same files -> status per file
```

## 4. The upload link primitive (D1 to D5)

### 4.1 Data model

New table `upload_links` (additive migration, RLS by `user_id` like every
tenant table):

| Column | Notes |
|---|---|
| `id` uuid PK | |
| `user_id`, `vault_id` | vault resolved by the minting tool with write permission |
| `kind` | `page` (L1/L2) or `import` (L3) |
| `token_hash` text unique, nullable | `Engram.Crypto.sha256_hex(raw)`; null for `import` |
| `session_hash` text unique, nullable | set at redeem |
| `folder_ciphertext`, `folder_nonce` | the prefix, encrypted like every stored path (same helper `Uploads` uses for `path_ciphertext`); no plaintext names in Postgres |
| `max_bytes`, `max_files`, `used_bytes`, `used_files` | counters, constant-time conditional update |
| `expires_at` | redeem deadline, mint + 15 min |
| `redeemed_at`, `session_expires_at`, `last_used_at` | session absolute cap and idle cap |
| `grant_id` or `api_key_id` | the issuing credential (one of them); a revoked issuer kills the link |
| `sources_ct`, `sources_nonce`, `results` | `import` only: sealed source list, per-file status map (codes and attachment ids, no names) |
| `files_key` text, nullable | `import` only: `sha256_hex` of the sorted `file_id`s (the idempotency key, 7.2) |
| `purge_after` | when the row may be deleted: `expires_at` at mint, raised to `session_expires_at` at redeem; for `import`, mint + `@import_max_s` (24 h), and every 7.2 re-run that resets a file raises it to now + `@import_max_s` in the same update. The job never snoozes past `purge_after - 1 h` (7.3), so the row outlives its job and the job can always record its last result |
| `inserted_at` | |

Indexes: unique `token_hash`, unique `session_hash`, `(purge_after)` for the
sweep, `(user_id) WHERE redeemed_at IS NULL AND kind = 'page'` for the
unredeemed-link cap (4.2), unique `(user_id, files_key) WHERE kind =
'import'`. `attachment_uploads.upload_link_id` references `upload_links`
`ON DELETE SET NULL` (a purged link's leftover sessions match no link
credential and expire on the existing idle pass).

Constants live once, in `UploadLinks`: `@link_ttl_s 900`, `@session_idle_s
1800`, `@session_max_s 21_600` (6 h, open question 3), `@import_max_s
86_400`, `@max_files = Direct.max_files()` (50, reused, not copied),
`@max_bytes_default 1 GiB`, `@max_bytes_ceiling 10 GiB`. Dead rows are
deleted by the existing hourly `AttachmentUploadExpiry` sweep (one more
paged delete on the `purge_after` index), not a new cron job. The sweep
never keys on `expires_at`: that is the 15-minute redeem deadline, and a
delete on it would drop a redeemed 6 h session (or a queued import) at the
next hourly pass, so the page's next part-urls call would answer 401
mid-upload.

### 4.2 Minting: `create_upload_link` tool

New MCP tool (not read-only, so F2's gates refuse read-only grants and
vaults). Input: `vault_id` (added by `with_vault_id/1`), `folder`
(required), `max_files` (1 to 50, default 50), `max_total_bytes` (optional).

- `folder` is cleaned by the same sanitizer note folders use
  (`Notes.PathSanitizer.sanitize/1`, as `create_markdown_note` does,
  `handlers.ex:818-829`); empty means vault root.
- `max_bytes = min(requested or default, ceiling, remaining
  :attachment_bytes_cap)`. Advisory only: real quota is re-checked per file
  (D8).
- Refused with a tool error when `Direct.enabled?/0` is false (flag off,
  self-host local or database storage): the reply points to
  `get_attachment_upload_target`.
- Output: prose for the model ("Give the user this link. It works once and
  expires at HH:MM UTC. Files go to `<folder>` in `<vault>`.") plus
  structured `{url, expires_at, folder, max_files, max_bytes}` and, for L2,
  `_meta.ui.resourceUri` on the tool and the raw token in the result's
  `_meta["engram.page/upload_link"]` (section 6.3).
- Per-user mint rate: reuse the MCP cost meter and rate limits
  (`docs/context/api-access-and-mcp-limits.md`); additionally at most 10
  unredeemed live links per user (one indexed count), so an agent loop
  cannot fill the table.

The URL is `https://app.engram.page/upload#<token>`. The token is in the
**fragment**: browsers never send it to Cloudflare, the Worker, the ALB or a
`Referer`, and chat link unfurlers fetch the page without it, so a preview
bot cannot burn the single use.

### 4.3 Redeem (single use)

`POST /api/upload-links/redeem {token}`. No bearer; `PreAuthRateLimit`
(per IP, path category) before anything, as on every unauthenticated route.
In one transaction, by `token_hash` with `FOR UPDATE` (F8's shape):

1. Row exists, `kind = page`, `redeemed_at IS NULL`, `expires_at > now`;
   the issuer is still live (grant not revoked, through the same
   `:oauth_grant` cache `Plugs.Auth` reads; API key not revoked); the
   account is not deleted or paused. Any failure answers one `410
   {error: "link_unavailable"}`: used, expired, revoked and unknown are
   indistinguishable.
2. Set `redeemed_at`, `session_hash`, `session_expires_at = now +
   @session_max_s`, and `purge_after = session_expires_at`.
3. Answer `{session_token, vault: {id, name}, owner_hint, folder,
   max_files, max_bytes, used_files, used_bytes, formats:
   Direct.formats(nil), part_size, session_expires_at}`. `owner_hint` is
   the account email masked (`t***@example.com`) for the phishing check in
   8.5.

Session tokens are `eul_` plus 32 random bytes, URL-safe, stored hashed.

Both secrets come from one shared helper, not a seventh and eighth copy.
The same random part (32 bytes, `Base.url_encode64(padding: false)`, an
optional prefix) is minted at six sites today: `password_reset.ex:39`,
`invites.ex:15`, `accounts.ex:605` (refresh token), `accounts.ex:1169`
(API keys), `device_flow.ex:510` (refresh token) and `oauth.ex:2408`
(`mint_token/1`: client secret, auth code, refresh token).
`setup_token.ex:148` mints the same encoding without a prefix but from
24 bytes (`@token_bytes 24`, 32 characters, documented as copy-pasteable).
Five of those hash it as plain `Engram.Crypto.sha256_hex/1` under their own
name (`invites.ex:120`, `accounts.ex:796`, `device_flow.ex:534`,
`oauth.ex:2413`, plus `PasswordReset`'s). `accounts.ex:796`
(`hash_refresh_token/1`) is public and also called from
`local_auth_controller.ex:236`; that caller is repointed too.

The P0 PR extracts `Engram.Crypto.OneTimeToken` with two functions:
`raw/0,1` (the random part; opts `prefix:` and `bytes:`, default 32) and `hash/1` (=
`Engram.Crypto.sha256_hex/1`). It deliberately does not return
`{raw, hash}` as one call, because two callers hash differently and must
keep doing so:

- API keys: `Accounts.hash_api_key/1` (`accounts.ex:1172-1176`) hashes an
  `engram_lk_` key as `sha256_hex("leveled:" <> raw)`. A combined
  `mint/1` returning the plain hash would store a hash that the lookup at
  `accounts.ex:966` never matches, so every leveled key minted after the
  change would fail auth. API keys repoint `raw/1` only and keep
  `hash_api_key/1`.
- Setup token: `setup_token.ex:155` normalizes before hashing. It repoints
  `raw(bytes: 24)` only, so its token stays 32 characters (the default 32
  bytes would silently lengthen it to 43 and contradict its moduledoc and
  `docs/context/self-host-setup-token.md`).

Every other site repoints both, and the `oauth.ex:2400-2406` comment that
says the minter is deliberately not shared is deleted. Stored hashes stay
valid: every repointed hash is byte-identical to today's (plain
`sha256_hex` of the same raw string). Test: one existing token of each
kind (invite, reset, refresh, device refresh, OAuth code, legacy and
leveled API key) minted before the change still resolves after it, and
each site's new raw value keeps today's length (43 characters plus prefix;
32 for the setup token).

### 4.4 The session credential reaches four routes

- `TokenResolver.resolve/2` gains one clause: an `eul_` token resolves only
  on surface `:upload_link`, to `{:ok, user, {:upload_link, link}}`, after
  checking `session_expires_at`, idle (`last_used_at`, bumped at most once
  a minute) and the issuer (as in redeem). On `:rest` and `:mcp` it is
  `{:error, :invalid_token}`.
- `:upload_link` is `:rest` plus link tokens. Exactly four routes declare
  it: `POST /attachment-uploads/direct`, `POST /attachment-uploads/complete`,
  `POST /attachment-uploads/:id/part-urls`, and `POST /logs` (#3120: the
  widget's client logs, write only, under the caller's log line budget). `download-targets` does not (it
  is a read; its own scope, router.ex:836-841).
- `Plugs.Auth` assigns `:upload_link`; `Permissions.vault_scope/1` returns
  `[{link.vault_id, :write}]` for it, so `VaultPlug` refuses any other
  `X-Vault-ID` with the existing 403. `RequireSession` gains
  `allow_upload_link: true`, set only on that sub-scope.
- The rest of `:authed_api` runs unchanged for it (statement timeout,
  rate limits, `AccountDeleted`, `RotationLockCheck`, `RequireOnboarding`),
  which is why it is a resolver clause and not a side door.

Default deny is tested over the whole route table (section 11).

### 4.5 Scope enforcement lives in `Direct`, not a plug (F14)

`AttachmentDirectController` passes `link: conn.assigns[:upload_link]` in
opts; `Direct.start/4`, `part_urls/4` and `complete/3` enforce it, so any
future caller (L3 included) inherits it:

- **Folder**: after `cast_start` has normalized `path`, it must sit under
  the link's decrypted prefix (segment-wise, `a/b` does not admit `a/bc`).
  Refusal `:outside_link_folder` (403).
- **No overwrite (D5)**: with `opts[:link]`, a live row at the path refuses
  `:exists` (409) before any session opens. A retried start of the same
  `client_upload_id` still returns its session (F6's idempotency runs
  first), and only when the stored session's `upload_link_id` equals the
  link's; otherwise `:upload_id_conflict`, so a replay can never hand a
  link credential a session it did not open.
- **No overwrite at commit too**: the start check alone races. A link
  session starts on an empty path, the owner's plugin then writes that path,
  and `complete` would replace the owner's file within the 6 h session. The
  session row carries `no_replace: true` (set when `upload_link_id` is
  set). The check lives once, in `Attachments.commit_row/8`, as a
  `no_replace: true` opt: its `commit_txn` already takes the path lock and
  re-reads `existing` (`attachments.ex:363-364`), and a live row there
  refuses `:exists`. The check sits after `own_write/2`, on its `:write`
  branch only: a live row holding the same bytes stays the existing
  `:unchanged` no-op, so an import job or session that retries after its
  own commit (an Oban retry, a lost response) reads success, not
  `:exists` for its own file. Without `no_replace` the opt is absent and
  nothing changes for REST, plugin or web overwrites. Every commit path already goes through it: direct and
  chunked `complete` via `Uploads.commit` (`uploads.ex:632`), the staged
  seal's commit, and `upsert_attachment/3` (L3's server route). `Uploads`
  passes the opt from the session row and ends the session `:exists`,
  aborting its object; `upsert_attachment/3` passes it from a
  `no_replace: true` attr. No per-caller copy, and no check-then-write in
  `RemoteImport`.
- **Counters**: inside the existing locked insert transaction, `UPDATE
  upload_links SET used_bytes = used_bytes + $b, used_files = used_files +
  $f WHERE id = $id AND used_bytes + $b <= max_bytes AND used_files + $f <=
  max_files RETURNING id`; no row means `:link_limit` (402 shape from
  `AttachmentRefusal`, naming `link_files` or `link_bytes`). Aborted
  sessions do not refund: simple, and errs on the safe side.
- **Ownership**: `attachment_uploads` gains nullable `upload_link_id`; with
  a link credential, `part_urls` and `complete` see only sessions whose
  `upload_link_id` matches. A link session cannot finish a session the
  user's web app opened, or the reverse.
- All plan gates of F6 still run first; the link only narrows (D8). Two of
  them do not live in `Direct` today (8.6): this spec moves them in first.

## 5. Layer 1: the upload page

- SPA route `/upload` (router SPA whitelist next to `/link`,
  `router.ex:940`; the frontend router; the Cloudflare Worker serves the
  SPA on `app.engram.page`, `docs/context/public-url-host-split.md`).
- Its own lazy entry, outside the Clerk shell: it reads `location.hash`,
  clears it with `history.replaceState` before any network call, redeems,
  then wires the existing modules instead of new ones:
  `setTokenGetter(() => session_token)` (F7), the link vault as the active
  vault for `X-Vault-ID`, `server-features` set from the redeem reply
  (formats, part size, direct on) through one new setter, and
  `directUpload(file, folder + "/" + name)` per file. No second upload
  implementation.
- UI (semantic markup, no div soup): a `<main>` with a heading naming the
  vault and folder, a `<form>` with a file `<input multiple>` and drop
  zone, a `<progress>` per file in an `<ol>`, remaining files and bytes,
  expiry time. Client-side pre-checks reuse `server-features`'
  executable-extension rule; the server stays authoritative.
- `409 exists`: retry once per suffix `name (1).ext`, `name (2).ext`, up to
  5, then show the conflict.
- `DirectFallback` (flag flipped off mid-session, rotation drain, v3 and v2
  refused): stop and tell the user to ask the assistant again. Link
  sessions have no server-route fallback in this spec (open question 4).
- Done screen: "N files added to `<folder>`. You can close this tab and
  tell the assistant." The agent learns about the files with
  `list_folder`, as for any other write.
- Signed-in check (8.5): if a Clerk session exists in this browser and its
  user differs from the link owner, a warning banner names the owner hint
  before any file is accepted.

## 6. Layer 2: MCP Apps widget

### 6.1 Resource and tool metadata

- `create_upload_link` carries `_meta: {ui: {resourceUri:
  "ui://engram/upload"}}` in `tools/list`. Hosts without MCP Apps ignore
  it and show the L1 prose.
- `Engram.MCP.Resources` gains a static app resource beside the note
  template: `resources/read` of `ui://engram/upload` returns the built
  widget HTML (`priv/static/mcp-app/upload.html`, one file, JS and the
  engram_core WASM inlined and loaded through `setSegmentCoreBytes`, so no
  `resourceDomains` are needed) with `mimeType:
  "text/html;profile=mcp-app"` and
  `_meta.ui.csp.connectDomains = ["https://api.engram.page", "<bucket
  virtual-host origin>"]` (both from config, one source:
  `attachment_api_base_url()` and the storage adapter's endpoint). It is
  listed in `resources/list` only as this one entry; `McpController`'s
  dispatch matches the `ui://` scheme before `Resources.parse/1`.
- Built from the same React entry as the page (D6), a second Vite build
  target with single-file output. The widget skips the fragment step and
  takes its token from the host (6.3).

### 6.2 CORS for host iframe origins

- **API**: new env `MCP_APP_ORIGINS` (exact or `https://*.domain`). The
  CORS plug echoes such an Origin **only** on `/api/upload-links/redeem`
  and the three `:upload_link` routes; everywhere else they get the
  existing first-allowlist answer. This is hygiene, not the control: CORS
  only binds browsers, and a stolen bearer token works from `curl`. The
  control is the resolver (4.4): an `eul_` token resolves on the three
  `:upload_link` routes only. The `*.domain` matcher is
  extracted from `McpOriginGuard.gateway_match?/2` into a shared
  `EngramWeb.OriginMatch` and both plugs call it. `null` is never accepted
  (an opaque-origin sandbox falls back to L1).
- **S3**: the same origins appended to `web_origins` in the
  `attachments_bucket` module call for staging, then prod (infra PR, F11).
  CORS grants nothing alone: every PUT still needs a 10-minute presigned
  URL. Methods stay GET/PUT/HEAD; no new headers.
- Candidate origins (to confirm in the matrix, not assumed): Claude's
  sandbox domain, ChatGPT's `*.oaiusercontent.com` widget domain, VS
  Code's webview scheme. Only origins seen in the matrix are added.

### 6.3 Token delivery

The tool result puts the raw link token in `_meta["engram.page/upload_link"]`
(F16: for the view, not the model). The `content` text carries the L1 URL as
well, as the fallback for hosts that render nothing. Both are the same
single-use token: the widget redeems lazily, on the first file drop, so
whichever surface the user actually uses wins; the other then shows
`link_unavailable`. The matrix checks, per host, that `_meta` really stays
out of model context; where it does not, that host is no worse than L1
(the model already sees the L1 URL).

### 6.4 Fallback inside the widget

The widget shows an "Open upload page" action (MCP Apps `ui/open-link`,
else a plain anchor to the L1 URL) when: WASM fails to load
(`SegmentCoreUnavailable`, a host CSP without `wasm-unsafe-eval`), the
redeem preflight fails (origin not allowlisted), or a part PUT fails at the
network layer (S3 CORS). A network failure before redeem leaves the token
unspent, so the L1 link still works.

### 6.5 Per-host test matrix

Run on staging (`mcp.staging...` connector, `MCP_APP_ORIGINS` set from
the first probe). Each cell records: renders, origin seen, `_meta` hidden
from the model, WASM ok, redeem ok, 40 MB upload ok, fallback shown when
broken on purpose.

| Host | Renders `ui://` | Expected path |
|---|---|---|
| Claude web | probe | L2, else L1 |
| Claude desktop (macOS, Windows) | probe | L2, else L1 |
| Claude mobile (iOS, Android) | probe | L2, else L1 (system browser) |
| ChatGPT web | probe | L2, else L1 |
| ChatGPT mobile | probe | L2, else L1 |
| VS Code (Copilot agent mode) | probe | L2, else L1 |
| Cursor, Codex, Claude Code (control) | no | L1 only; must not break |

A host joins `MCP_APP_ORIGINS` only after its row passes. The first step is
a no-upload probe widget that only reports its Origin and CSP, so origins
are measured, not guessed.

## 7. Layer 3: ChatGPT `openai/fileParams`

### 7.1 Probe first

Done 2026-12-23, and the probe tools are removed (#3278). ChatGPT sends
`download_url`, `file_id`, `file_name` and `mime_type`; the URLs are on
`oaisdmntpr<region>.blob.core.windows.net`. The plan was:

Before code: one staging tool that echoes the argument shape it receives
(field names only, with `download_url` replaced by its scheme and host) and
logs nothing else. This fixes F17: the object fields, the `download_url`
host or hosts, the URL lifetime, the URL length (`SsrfGuard` refuses URLs
over 2048 bytes, `ssrf_guard.ex:46, 216`; signed URLs can exceed that, and
the cap is raised for this caller only if the probe shows it), and whether
a name and mime type arrive.
The host rule (7.3) comes from it.

### 7.2 Tool and job

- Tool `import_chat_files`, ChatGPT-only by metadata:
  `_meta: {"openai/fileParams": ["files"]}`, input `files` (array, 1 to
  20, items `{download_url, file_id, file_name?, mime_type?}`: ChatGPT
  needs these exact names declared),
  `folder`, `vault_id`. Not read-only. Other hosts list it but cannot fill
  `files` from chat; the description says so and points to
  `create_upload_link`.
- The handler validates cheaply in the request (flag, `Direct.supported?`
  or server route available, each URL through `SsrfGuard.validate_url/1`
  plus the host allowlist, folder sanitize, count) then creates an
  `upload_links` row of kind `import` (folder, `max_files = length(files)`,
  `max_bytes` as 4.2) with `sources_ct` = the source list sealed under the
  user's DEK (envelope seal, AAD `"upload_links\0sources\0" || id`), and
  enqueues `Engram.Workers.ImportRemoteAttachments` with args `{link_id,
  user_id}` only. No URL ever goes into job args, logs or telemetry.
- Idempotency: the row is keyed by `(user_id, files_key)` (sha256 of the
  sorted `file_id`s, unique index, 4.1); a repeat call within the row's
  life returns the existing row's status instead of a second import. That
  is also how ChatGPT polls: the tool answers after up to 20 s with
  per-file results, or "still importing, call again with the same files".
  A repeat call carries fresh `download_url`s: for every file whose status
  is retryable (`source_expired`, a transport error), the handler re-seals
  the new URLs into `sources_ct`, resets those files to pending and
  re-enqueues the job (unique on `link_id`). Without this, the advertised
  recovery ("the user re-runs the tool") would return the stale
  `source_expired` until the row is purged.
- A repeat call never reports a file as saved once its attachment left the
  vault (deleted or in trash): that file is imported again, and its slot on
  the link comes back. `exists`, `encoding_refused`, `redirect_refused` and
  `ssrf_refused` are retried too, but only by a call made after a finished
  reply told the client about them, and at most 5 times per row, so a client
  that polls or never stops calling cannot loop on them. (#3278)
- A URL the checks refuse (not a ChatGPT file host) refuses that file only,
  as `link_refused` with a pointer to `create_upload_link`; its URL is
  dropped before anything is stored. The files key covers every file of the
  call, so a file accepted later joins the same row. With no usable URL and
  no earlier row, no row and no job is made. (#3278)
- New queue `attachment_import` (limit 2 per worker node, worker role
  only). Not the v3 lane: pulls are network-bound and would starve seals.
  Memory per job is bounded below.

### 7.3 Pull per file (logic in `Engram.Attachments.RemoteImport`)

1. Decrypt sources; for each file not yet done, `SsrfGuard.resolve/2`
   (https, 443, public, pinned) and the host rule. The `download_url` is
   fetched exactly as ChatGPT sent it, from one of:
   - a real subdomain of `oaiusercontent.com` (each label checked);
   - an Azure Blob account, `[a-z0-9]{3,24}.blob.core.windows.net`, that
     Azure says is in OpenAI's Microsoft tenant. Anyone can register an
     account with a ChatGPT-like name, so the name alone proves nothing.
     `Engram.Attachments.BlobOwner` sends the account a fixed request with a
     dummy bearer token and reads the tenant from the `401`'s
     `WWW-Authenticate` header: only the account name comes from the caller,
     no redirect is followed, 5 s in all. It runs in the job, never in the
     request. Another tenant is `owner_refused`; no clear answer is
     `owner_unchecked`, refused too but retryable. A pass is cached for an
     hour, a refusal for a minute, and a user gets 40 uncached checks an hour;
   - an extra exact host in `OPENAI_FILE_HOSTS` (optional, no owner check).

   Anything else is refused before any lookup.
2. Open a pinned Mint connection (the connect and TLS code extracted from
   `Cimd.HttpFetcher` into `Engram.Http.PinnedFetch`, shared by both; CIMD
   keeps its 64 KiB buffered cap, import uses the streaming form). 10 s
   connect budget, 60 s idle read timeout, and an absolute per-file
   deadline (as the CIMD fetcher's hard budget, a killed task): `30 s +
   cap / 1 MB/s`, counted from the request. The URL's expiry gates only
   the start of the request, never the transfer: a signed URL is checked
   when the request arrives, and a body already flowing finishes after it.
   Capping the transfer at expiry would kill a 1 GB file at 2 MB/s (about
   500 s) on a URL with 5 minutes left, and every re-run would fail the
   same way, so that file could never import. With idle
   alone, a host sending one byte every 59 s holds one of the queue's 2
   slots per node for days. The request sends `Accept-Encoding: identity`
   and refuses a response whose `Content-Encoding` is anything else (Mint
   does not decode, so a gzip body would otherwise be stored as the file,
   and a decoding client would open a decompression bomb past the cap).
3. Redirects: at most 2, each `Location` must itself pass step 1 (https,
   host rule, public pinned address); anything else is
   `redirect_refused`.
4. `200` only. `Content-Length` larger than the cap refuses before reading.
   With no `Content-Length`, a file over the single request is read twice
   inside its deadline: once to count its bytes, then into the staged
   session, which needs the size up front.
   The cap is `min(Billing.cap(user, :max_file_bytes), link bytes left)`
   and is enforced on bytes actually streamed, so a missing or lying
   length cannot pass it.
5. Name and type: `file_name` arg, else `Content-Disposition` filename, else
   `file_id`; basename only, sanitized like any attachment path. The first
   bytes are sniffed (8.3) before anything is stored.
6. Up to `BodyLimits.max_bytes` (11,000,000): buffer, then
   `Attachments.upsert_attachment/3` (the server route REST and MCP
   already use; server-sealed, all gates once 8.6 moves them in, no
   plaintext in S3). The folder check goes through the same `UploadLinks`
   check (D1); no-overwrite is the `no_replace` attr, checked once in
   `commit_row/8` under the path lock (4.5). This is not a second
   seal path: it is the staged spec's own small-file rule (E5 and section
   8: staged start refuses files up to `BodyLimits.max_bytes` with
   `use_single_request`, and they keep the single-request route). L3 adds
   no seal code; the size split is the staged spec's, one threshold.
7. Larger: a staged session on the staged spec's final interface:
   `Direct.start/4` with `seal: :server` and `link:` opts opens the
   session in the **staging bucket** (`Storage.staging_bucket/0`, its own
   unversioned bucket, `STORAGE_STAGING_BUCKET`) at key
   `Storage.staging_key/2` = `<user_id>/<upload_id>`. The server itself
   calls the S3 adapter's `upload_part` with `Storage.staging_opts/0` and
   the new `checksum_sha256` option per 8 MiB part (the same pin the
   agent's presigned PUT carries), then `Direct.complete/3`, which reads
   ListParts, stores the per-part sums and moves the session to `staged`,
   then enqueues `Engram.Workers.SealAttachment` (queue
   `attachment_verify_v3`, unique on `upload_id`, args `%{"upload_id",
   "user_id", "vault_id", "size_bytes"}`, all four required). At most one
   part in memory. **L3 never reads or writes `part_sums_ct`**: that
   column is sealed under the file key and opened only through
   `Engram.Attachments.Seal`; L3 only uploads parts and calls complete,
   and the sums come from S3's ListParts, never from L3's own hashing.
8. Record the per-file result (`committed`, `sealing` with upload id, or an
   error code). When all files are terminal, null `sources_ct`.

Files go one at a time. Staged sessions count toward the server route's cap
of 4 open sessions per user until they commit, sealing included (staged
spec section 7, `Uploads` `@max_open_sessions`). A Library import of 20
MP4s would otherwise end files 5 to 20 refused while files 1 to 4 wait in
the seal lane. So a staged start refused for the open cap, the v3 hourly
budget or a busy lane (`staged_unavailable/busy`) is not terminal: the job
records the file as `waiting` and returns `{:snooze, 30}`, bounded by the
source URL's expiry (a file not yet started by then cannot start) and by
`purge_after - 1 h`, whichever comes first; at that bound the file ends
`source_expired` (written while the row still exists, since the sweep
deletes only past `purge_after`) and the 7.2 re-run path recovers it. The
job re-reads `results` on every run, so files a re-run resets while the
job is snoozed are picked up by that same job (the re-enqueue is a no-op
under the `link_id` unique). The same bound holds inside one run, not
only at snooze: one run walks up to 20 files, each with its own deadline
(Pro's 500 MB is 30 + 524 s), so a run that starts just before
`purge_after - 1 h` could still be fetching hours later, after the sweep
deleted the row. So the job starts a file only while `now + that file's
deadline < purge_after - 60 s`; otherwise it records the file
`source_expired` and stops. The per-file deadline is clamped to 55 min so
one file always fits the 1 h margin (only a hand override above about
3.3 GB at 1 MB/s reaches the clamp).

**Interface source.** Step 7 uses the staged spec's "interface other specs
may rely on" (branch `docs/mcp-direct-uploads-spec` @ 071b7ad0f, section
13): staging bucket and key, state `staged`, `part_sums_ct` behind
`Engram.Attachments.Seal`, `SealAttachment` args and queue, flag
`mcp_staged_uploads`. L3 ships, small and large files together, after
that spec's backend PR: L3's own gate below needs `Storage.staging_bucket/0`,
which that PR adds, so an earlier small-files-only release is not possible
as specified (open question 6).

**Off when staged uploads are off.** Staged uploads are off when
`STORAGE_STAGING_BUCKET` is unset (`Storage.staging_bucket/0` returns nil),
which is every self-host and local-adapter install. L3 is then off as a
whole, small files included: `import_chat_files` is not listed and a call
answers a tool error pointing to `create_upload_link` (or, where that is
off too, `get_attachment_upload_target`). One predicate,
`RemoteImport.enabled?/0` = `mcp_file_params` flag and
`Storage.staging_bucket/0 != nil`, gates the listing, the handler and the
job (which re-checks it and ends `disabled`). Large files additionally need
`mcp_staged_uploads`; with it off, files over 11 MB end `too_large_for_import`
with a pointer to the upload link.

ChatGPT URLs are short-lived (lifetime from the probe). A queue wait past
it ends the file as `source_expired`; the user re-runs the tool.

## 8. Security

### 8.1 SSRF (L3)

- Reused guard (F9): https only, port 443 only, no userinfo or fragment,
  every resolved address public (RFC 1918, loopback, link-local
  `169.254/16` including instance metadata, CGNAT, ULA, v4-mapped v6), a
  split answer refuses the whole name.
- **DNS rebinding**: the connection goes to the pinned address the guard
  approved, with the hostname used only for SNI and certificate checks;
  nothing re-resolves.
- Host rule on top (7.3): an attacker-crafted `download_url` (prompt
  injection asking ChatGPT to call the tool with a URL of its choice) can
  only reach OpenAI's file hosts.
- Redirects: each hop is a fresh guard plus host rule check; any other host
  is refused, never followed.
- Egress is from worker tasks inside the VPC; the guard is the control,
  not network position.

### 8.2 Streamed size cap

Counted on bytes received, never trusted from headers; abort and discard on
exceed (`too_large`, naming the cap). Staged parts already PUT are aborted
through the staged session's abort path. Worst-case memory per job: 11 MB
buffer or one 8 MiB part plus Mint buffers.

### 8.3 Content sniffing (L3 only; L1/L2 bytes are sealed before we see them)

- Refuse executables by magic bytes regardless of name: PE (`MZ`), ELF,
  Mach-O (all four magics and fat), `#!` scripts. The pure check goes in
  `engram_core` (Rust-first rule) with golden vectors, exposed through the
  NIF.
- The extension blocklist (`MimeWhitelist`) still applies to the name.
- On text-only plans (`attachments_all_types?` false), the sniffed type
  must be text (valid UTF-8 in the first 8 KiB, no NUL), not merely a
  claimed `text/*`. The decision is the shared `Attachments.plan_gate/2`
  (8.6) applied to the sniffed type, not a separate check here.
- Stored mime: inferred from the extension, as the server route does; a
  sniff that contradicts it (image bytes under `.txt`) is stored as the
  sniffed type.

### 8.4 Secrets never logged

- `download_url`, the link token and the session token: added to
  `filter_parameters` (`download_url`; `token` is already there, F13);
  never in Oban args, telemetry tags, Sentry breadcrumbs or tool error
  text. Capture tests assert it (as the v3 spec does for `sealed_lens`).
- The link token sits in the URL fragment, so access logs never see it.
- `results` stores codes and attachment ids only.

### 8.5 Link token threat model

| Threat | Control |
|---|---|
| Link leaks (shared chat, screenshot, transcript export) | single use; 15 min to redeem; after redeem the URL is dead (D2); write-only and no-overwrite (D5), so a thief can add at most the link's remaining files and bytes into one folder, never read, list or replace |
| Session token leaks | lives only in page memory and `Authorization`; reaches three upload routes in one vault and folder, and log writes in that vault; idle 30 min, absolute 6 h; dies with the issuing grant or key |
| Replay of redeem | `FOR UPDATE` + `redeemed_at IS NULL`; a race loses with `410` |
| Replay of start/complete | existing idempotency by `client_upload_id`; counters reserve once |
| Scope escalation: other vault | `VaultPlug` against `[{vault, :write}]` |
| Scope escalation: other folder | segment-wise prefix check after normalization, in `Direct` |
| Scope escalation: other routes | resolver resolves `eul_` only on `:upload_link`; route-table test |
| Scope escalation: other sessions | `upload_link_id` ownership on part-urls and complete |
| Escalation beyond the agent's grant | minted only by a write-capable credential for a vault it can write; a revoked grant or key kills redeem and session |
| Phishing (someone sends you a link into THEIR vault) | the page names the vault and masked owner; a signed-in different user gets a warning before any file is taken |
| Preview bots burning the single use | fragment is not fetched by unfurlers |
| Brute force | 256-bit tokens; per-IP `PreAuthRateLimit` on redeem; uniform `410` |
| Link spam by a looping agent | 10 unredeemed live links per user; MCP rate limits |

### 8.6 Plan caps re-checked server side

Every file, every layer: `Billing.cap(user, :max_file_bytes)`,
`attachments_all_types?` (`allow_mime`), quota against
`:attachment_bytes_cap` net of nothing (no overwrite), the v3 hourly budget,
open-session caps, executable blocklist. A downgrade between mint and upload
is seen at the next start.

**Two gates are controller-only today and must move first (P0).** The
text-only plan gate and the attachments-enabled gate are not in the domain
functions L3 calls:

- `Direct.start/4` defaults `allow_mime` to accept everything
  (`direct.ex:494`, `Keyword.get(opts, :allow_mime, fn _ -> true end)`); only
  `AttachmentDirectController` passes the real predicate
  (`attachment_direct_controller.ex:78, 322-326`).
- `Attachments.upsert_attachment/3` checks path, blocklist and size
  (`attachments.ex:72-90`) but not the text gate, which sits in
  `AttachmentsController.do_upload_gated/4` (`attachments_controller.ex:140`)
  and again in `AttachmentUploadsController` (`:231`).
- `AttachmentsController.attachments_feature/1` (`:1190`) runs only in the
  three controllers.

So a worker calling `upsert_attachment/3` or `Direct.start/4` directly, as
L3 does, would let a free text-only account import an MP4, exactly the
reports in the issue. Fix once, in the shared functions (F14): one
`Attachments.plan_gate(user, mime)` (text gate plus attachments-enabled,
built on `Billing.attachments_all_types?/1` and the existing `text_mime?/1`)
called inside `upsert_attachment/3`, `Uploads.start` and `Direct.start/4`;
`Direct` derives the predicate from `user` and no longer takes `allow_mime`
from callers (fail closed). The three controller copies are deleted, keeping
their 402 response shapes through `AttachmentRefusal`; that includes the
server route's own `attachments_enabled` check (`attachments_controller.ex:109`),
a fourth copy. `text_only?/1` and `text_mime?/1` move from
`AttachmentsController` into `Attachments` (the domain must not call a
controller). `plan_gate/2` runs before `MimeWhitelist.check` in each
function, keeping today's order (`attachments_controller.ex:136-139`: a
text-only user sending `.exe` gets the 402 upgrade answer, not 415).
Existing callers are unaffected: each of the three functions has exactly
one caller today (`attachments_controller.ex:329`,
`attachment_direct_controller.ex:80`, `attachment_uploads_controller.ex:67`),
which already ran the same gates first, so REST, plugin and web answers do
not change. L3's sniff (8.3)
feeds the sniffed type into that same gate instead of a third text check.
Test: an L3 import and a direct `upsert_attachment/3` call of a PDF for a
text-only user both refuse `attachment_must_be_text` (fails today).

With that move, all of it is gate code in `Direct.start/4`, `Uploads` and
`Attachments.upsert_attachment/3`; this spec adds no second copy.

## 9. Observability

- Counter `[:engram, :upload_links, :event]` tagged `event: minted |
  redeemed | refused | upload | import_file`, `layer: l1 | l2 | l3`,
  `reason` (bounded set). No token, URL, path or name.
- `[:engram, :attachments, :remote_import]`: bytes, duration, result,
  mime class. Result `ssrf_refused` or `redirect_refused` above zero
  alerts (someone probing).
- Existing `direct_start` counter gains `via: link`.

## 10. Rollout, flags, revert

Flags are `ServiceConfig` booleans in `Overrides` `@flags`, covered by
`FlagKeysTest`, default off, flipped in `engram-infra`
`service_flags.json` by a flags PR that ships with its pre-built green
revert PR.

| Phase | What | Flag | Revert |
|---|---|---|---|
| P0 | Backend PR: table, `UploadLinks`, resolver clause, `Direct` scope opts, tool, redeem route, page entry. Everything dark. | `mcp_upload_links` off | revert the PR; the table is additive and empty |
| P1 | Staging: flag on, L1 matrix rows (all hosts, L1 only) | `mcp_upload_links` | flags revert PR: tool unlisted and refused, redeem `410`, live sessions' next call `401` |
| P2 | Prod L1 (Todd's yes, prod flag) | same | same; uploaded files are ordinary v3 rows, nothing to clean |
| P3 | Widget build, `ui://` resource, CORS path scoping, probe widget on staging, then `MCP_APP_ORIGINS` + S3 CORS infra PR (staging) | `mcp_upload_widget` off | flag off drops `_meta.ui` from the tool and `resources/read` refuses `ui://`; infra revert PR removes origins |
| P4 | Prod L2 per host, as each matrix row passes (infra PR touches prod CORS: Todd's yes) | `mcp_upload_widget` | same |
| P5 | L3 probe tool on staging (no storage) | `mcp_file_params` off | flag off unlists the probe |
| P6 | L3 import, all sizes, after the staged spec's backend PR and staging bucket ship | `mcp_file_params`, effective only with `STORAGE_STAGING_BUCKET` set (large files additionally need `mcp_staged_uploads`) | flag off: tool refused, queued jobs finish nothing new (they re-check the flag and end `disabled`, nulling sources) |

`mcp_upload_widget` and `mcp_file_params` require `mcp_upload_links` (one
check in `UploadLinks.enabled?/1`), so one flag turns everything off.

## 11. Tests that prove each layer

TDD; each test fails before its code. Targeted runs locally, full suite on CI.

**Primitive (P0)**
- Redeem once: `200`; second redeem `410`; expired `410`; revoked grant
  `410`; unknown `410` with the same body (fails today: no route).
- Session token on each of the three direct routes and `POST /logs` works; on every other
  route in `Router.__routes__()` it is `401` (route-table test; fails if a
  future route forgets the surface rule).
- Wrong `X-Vault-ID` `403`; path outside folder `403
  outside_link_folder`; `a/b` link refuses `a/bc/x`; `..` refused.
- Existing path `409 exists`, nothing written, existing row unchanged.
- Path empty at start, written by the owner before `complete`: the link
  session ends `exists`, the owner's row is unchanged (fails with a
  start-only check).
- A link session replaying another session's `client_upload_id` gets
  `upload_id_conflict`, never that session.
- A redeemed link survives an `AttachmentUploadExpiry` run 20 minutes after
  mint (fails if the sweep keys on `expires_at`); a row past `purge_after`
  is deleted.
- 21st file on a 20-file link `402 link_files`; bytes over `link_bytes`;
  two concurrent starts cannot both pass the last slot (counter race test).
- Link session cannot `complete` a session opened by a Clerk session, and
  the reverse.
- Text-only plan: a PDF via link refused by the existing `allow_mime`
  gate; `.exe` refused by the blocklist (proves D8 reuse, not new code).
- Wiring proof (F14 doc): delete the scope check line, the folder and
  ownership tests go red.
- Capture test: no token in logs, telemetry or Sentry for a full flow.

**L1 (P1)**
- Frontend unit: fragment cleared before the first fetch; `exists` suffix
  retry; `DirectFallback` shows the re-ask message.
- Staging e2e (`e2e/headless/direct_attachments.ts` gains a link client):
  mint via MCP fixture token, redeem, upload a 40 MB file, `?raw=1`
  byte-identical, v3 row; reopen link `410`.

**L2 (P3, P4)**
- `resources/read ui://engram/upload` returns the mime and CSP; flag off
  refuses it.
- CORS: an `MCP_APP_ORIGINS` origin is echoed on the link routes and
  NOT on `/api/notes` or `/api/mcp` (fails today).
- Matrix rows of 6.5, recorded in the PR.

**L3 (P5, P6)**
- SSRF table against `SsrfGuard` stub resolver: `http://`, port 8443,
  userinfo, `169.254.169.254`, a name resolving to `10.0.0.5`, a split
  public and private answer, an off-list host, a redirect from an allowed
  host to `127.0.0.1`, a redirect to an off-list host: all refused, no
  connection opened to the bad address.
- Rebinding: resolver returns public then private; the fetch dials the
  first pinned address only.
- Size: lying `Content-Length` and chunked body over the cap aborted at
  the cap; staged parts aborted.
- Sniff golden vectors (Rust): PE, ELF, Mach-O, `#!` named `.pdf`
  refused; UTF-8 text accepted on text-only; PNG named `.txt` stored as
  image.
- `download_url` absent from `oban_jobs.args`, logs and Sentry (capture).
- Same `file_id`s twice: one import, second call returns status. After a
  file ends `source_expired`, a third call with fresh URLs imports it.
- Text-only user: a PDF by L3 (server route and staged) refuses
  `attachment_must_be_text` via the shared gate (fails today: the gate is
  controller-only).
- Six files over 11 MB with the open-session cap at 4: all six commit
  (files 5 and 6 snooze, none end refused).
- A body trickled under the idle timeout ends at the absolute deadline; a
  `Content-Encoding: gzip` answer is refused. A body that starts before
  the URL's expiry and is still flowing after it completes (fails if the
  deadline is capped at the URL's expiry).
- A run that would start a file whose deadline crosses
  `purge_after - 60 s` records it `source_expired` instead (fails if the
  job starts it and the sweep deletes the row mid-fetch).
- A link session whose commit is retried after it already committed reads
  `:unchanged`, not `:exists`; a REST upload over a live row still
  replaces it (fails if `no_replace` runs before `own_write/2` or defaults
  on).
- A file still `waiting` at `purge_after - 1 h` ends `source_expired` and
  that result is readable; a re-run raises `purge_after` (fails if the
  sweep can delete the row under a snoozed job).
- 5 MB file lands via the server route; 40 MB file lands via staged +
  `SealAttachment` (after the staged spec); L3 never touches
  `part_sums_ct` (a lint or grep test: no reference outside
  `Engram.Attachments.Seal`); `SealAttachment` enqueued with all four args.
- Staging bucket unset (self-host config): `import_chat_files` unlisted,
  a direct call refused, a queued job ends `disabled`, even with
  `mcp_file_params` on (fails without the `staging_bucket` term).

## 12. Module plan and reuse

| Module | Change |
|---|---|
| `Engram.Attachments.UploadLinks` (new) | owns the link: mint, redeem, session check, scope check, counters, constants |
| `Engram.Auth.TokenResolver` | `eul_` clause on `:upload_link` only |
| `EngramWeb.Plugs.Auth`, `Permissions`, `RequireSession` | assign link; vault scope from link; `allow_upload_link` |
| `Engram.Attachments.Direct` | `opts[:link]` in `start/4`, `part_urls/4`, `complete/3`; `:exists`, `:outside_link_folder`, `:link_limit` refusals; `Uploads` passes the session's `no_replace` to `commit_row/8`; the plan gate derived from `user` instead of a caller-passed `allow_mime` |
| `Engram.Attachments` | `plan_gate/2` (text-only and attachments-enabled, moved out of three controllers) called in `upsert_attachment/3`; `text_only?/1` and `text_mime?/1` moved in from the controller; `no_replace` opt checked once in `commit_row/8` under the path lock |
| `Engram.Crypto.OneTimeToken` (extracted) | `raw/0,1` and `hash/1` for random secrets; `PasswordReset`, `Invites`, `Accounts` refresh tokens, `DeviceFlow`, `OAuth` and `UploadLinks` repoint both; `Accounts` API keys and `SetupToken` repoint `raw` only (their own hash) |
| `AttachmentRefusal` | three new codes, existing 402/403/409 shapes |
| `AttachmentDirectController` | passes `link:`; no logic |
| `UploadLinksController` (new, thin) | redeem |
| `Engram.MCP.Tools` / `Handlers` | `create_upload_link`, `import_chat_files`; regenerate `mcp-tools.json` (TDQS) |
| `Engram.MCP.Resources`, `McpController` | `ui://engram/upload` |
| `EngramWeb.Plugs.CORS`, `McpOriginGuard`, `EngramWeb.OriginMatch` (extracted) | path-scoped app origins; shared wildcard matcher |
| `Engram.Http.PinnedFetch` (extracted from `Cimd.HttpFetcher`) | pinned Mint connect, streaming body |
| `Engram.Attachments.RemoteImport`, `Engram.Workers.ImportRemoteAttachments` (new) | L3 pull |
| `engram_core` | `sniff_executable`, `sniff_text` with goldens |
| `AttachmentUploadExpiry` | also deletes links past `purge_after` |
| Frontend | `/upload` entry, widget build target, one `server-features` setter |
| Migration | `upload_links`; `attachment_uploads.upload_link_id` |

Reused, not duplicated: single-use token shape and `sha256_hex` (F8), path
encryption, `PathSanitizer`, every plan gate and quota (F6, F15), the client
sealing and `directUpload` (F7), `setTokenGetter` and
`setSegmentCoreBytes`, `SsrfGuard`, the pinned Mint fetch, the server route
and staged pipeline, `PreAuthRateLimit`, `ServiceConfig` flags, the expiry
cron. New only where nothing existed: the link table (a scoped capability
has no current home), the import queue, the sniff check.

## 13. Infra needs (staging first; prod items need Todd's yes)

1. `MCP_APP_ORIGINS` env in the ECS task definition (measured origins only).
2. Those origins in `web_origins` of the `attachments_bucket` module call.
3. None for the file hosts: `OPENAI_FILE_HOSTS` is optional (7.3).
4. Three keys in `service_flags/schema.json` and the env files.

No new bucket, prefix, IAM statement, task or KMS key for L1/L2. L3's large
files use the staged spec's infra (its own unversioned staging bucket and
`STORAGE_STAGING_BUCKET` on the task); nothing extra here.

## 14. Cost

L1 and L2 cost what a web upload costs today (presigned PUTs, one verify):
about $0.0007 in S3 requests per GB and no ALB bytes. L3 small files: one
download into a worker (internet egress into AWS is free; NAT gateway data
processing, if worker egress goes through NAT, about $0.045 per GB,
not verified against our network setup) plus the server route. L3 large
files add the staged spec's costs (about $0.002 per GB in requests). No new
always-on resources. Volume unknown; the counters in section 9 measure it.

## 15. Open questions for Todd

1. **Link alone is enough to upload (no sign-in on the page).** Needed for
   the widget, where sign-in is impossible. Risk: a leaked, unredeemed link
   lets someone add files (never read or replace) to one folder for 15
   minutes. Default: yes, link alone.
2. **Link uploads never overwrite**, they add `name (1).ext`. Default: yes.
3. **Session length**: 30 min idle, 6 h absolute. Default: yes.
4. **No server-route fallback for link sessions** (if direct upload breaks
   mid-session, the user asks for a new link once the flag issue is fixed).
   Default: yes, revisit if refusals show up in the counter.
5. **Prod CORS for chat host sandbox origins** (API on four routes, S3
   bucket), added per host as its matrix row passes. Default: yes.
6. **L3 ships in one phase, after the staged spec's backend PR** (all
   sizes together), not as an earlier 11 MB-only release. Why: L3's gate
   (`RemoteImport.enabled?/0`) needs `Storage.staging_bucket/0`, which only
   that PR adds, so an early release would need a second gate or a
   self-host carve-out of its own; and the small-file route is the staged
   spec's own rule (E5), so tying the two releases keeps one size split
   and one seal entrypoint per size, never an L3-only path. Cost: ChatGPT
   import of small files waits for the staged backend PR. Default: yes,
   one phase.
7. **New Oban queue `attachment_import`, limit 2 per worker node.**
   Default: yes.
