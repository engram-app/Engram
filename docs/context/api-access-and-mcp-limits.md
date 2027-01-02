# API access and MCP limits: one cost meter, every tier, every credential

_Last verified: 2026-12-08 (#2875)_

**Read this before** adding a plan gate on API keys or MCP, re-adding a
connection cap, or answering "is the API Pro-only?" (it is not).

## The model

A personal API key works on **every route** (REST, `/api/mcp`, the sync
sockets) on **every tier**. A user may hold **any number** of MCP
connections, OAuth grants and API keys alike. Nothing is gated by which
credential called; cost is metered where it is incurred.

| Limit | Free | Personal | Starter | Pro | Where it is enforced |
|---|---|---|---|---|---|
| `ai_searches_per_day` (the embed cost meter) | 50 | unlimited | unlimited | unlimited | `Engram.Search.search/4` via `Engram.DailyBudget`, every transport |
| `interactions_per_day` (every successful MCP `tools/call` but `list_vaults`, `mention_notes` and `get_account`, any credential; successful REST with an API key, plugin excepted) | 60 | 400 | unlimited | unlimited | `Engram.DailyBudget` from `McpController` `tools/call` dispatch (refusal is an `isError` tool result with the reset time and upgrade link) and `Plugs.RequireInteractionsBudget` (REST 402) |
| `notes_cap` | 2,000 | 5,000 | 20,000 | 40,000 | note creates and restores (`Notes.check_notes_cap/2`); edits, reads and deletes of an over-cap account are never refused |
| `folders_cap` (per vault, every folder a listing shows) | 1,000 | 2,500 | 10,000 | 20,000 | new folders by any create, new note or new file (`Engram.Folders.Rows`, 402 `folders_cap_exceeded`, socket `folders_cap_reached`); notes and files in folders the vault has, moves, renames and undo are never refused; plugins before 1.48.0 still get a new note's folder |
| `index_points_cap` (search points, chunk rows) | 12,000 | 30,000 | 120,000 | 240,000 | `Indexing` floor + daily budget sweep (10:02 re-verify, always on); points cap = `notes_cap` x 6 |
| `note_points_cap` (points per note, merged past it) | 128 | 1,024 | 1,024 | 1,024 | `Indexing.cap_chunks/3` |
| `api_rps_cap` (API-key traffic, per user per second) | 30 | 30 | 30 | 30 | `RequireApiRpsBudget`; `0` also refuses API-key sockets (`ChannelGate.api_access/2`) |
| `mcp_tool_calls_per_min` (MCP `tools/call` without an API key, i.e. OAuth; `mention_notes` is not counted, but 0 refuses it too) | 120 | 120 | 120 | 120 | `McpController.handle/2`, 429 + `Retry-After`; off when limits are not enforced (self-host) |
| `rest_writes_per_min` (REST `POST /api/notes`, every caller but an API-key script; sustained window 2x per 10 min) | 300 | 300 | 300 | 300 | `SyncRateLimit.check_rest_write/1`, 429 + `Retry-After`; off when limits are not enforced (self-host) |
| `PreAuthRateLimit` (per endpoint family) | 600/min | 600/min | 600/min | 600/min | `:authed_api` pipeline |
| `obsidian_connections_cap` / `concurrent_devices` | 2 | unlimited | unlimited | unlimited | OAuth consent / device-flow authorize (UNCHANGED) |
| MCP connections | unlimited | unlimited | unlimited | unlimited | none (removed) |
| `api_write_enabled` | — | — | — | — | removed |

Every stored note is searchable on every tier. The separate search-coverage
cap (`indexed_notes_cap`, 2,000 on Free) was removed on 2026-10-17, when Free
`notes_cap` dropped from 10,000 to 3,000. Notes it had skipped re-index on
their own through `ReconcileEmbeddings` (it selects every note with no dense
hash). The note caps are static `LimitKeys` defaults (2,000 / 5,000 / 20,000 / 40,000, owner decisions 2026-10-19 and 2026-10-26; there is no flag and `/billing/config` no longer reports `plan_limits`), and
`/billing/usage` always reports `index_points` and `floor_notes` (notes on keyword-only search). `plan_state.indexed_notes_cap` (always `nil`), `/billing/usage`
`indexed_notes` (`limit: nil`), `/api/index-status` and bootstrap
`index_status` (always zeros) are compat shims for older plugins and SPA
bundles, to remove in a later contract PR.

`/billing/usage?fields=notes` answers `tier` and `usage.notes` alone, in constant
time (the stored `usage_meters.notes_count`). The plugin's full-account check
uses it (#3448). Other `fields` values get the full answer.

`api_rps_cap` stays a limit key rather than a constant so a per-user
override can lift it, or set it to `0` as a kill switch for one abusive key
owner (REST and socket both refuse).

## What counts against the daily limits

Two meters, one owner: `Engram.DailyBudget` (bucket key, 00:00 UTC fixed
window, cap lookup, check, charge, refusal analytics and copy, usage). Every
caller checks first (a `peek`, spends nothing) and charges after the work, so
concurrent calls can overshoot by what is in flight (permissive, like every
limiter). Uncapped users (paid, `-1` override, self-host) never touch the
limiter: they are counted in the PromEx counter
`engram_prom_ex_rate_limiter_daily_budget_unmetered_total{kind,surface,tier}`.

`interactions_per_day` (Free 60) counts every SUCCESSFUL MCP `tools/call`
(after argument validation; a tool error (`isError`) spends nothing;
`list_vaults` is neither charged nor refused; `tools/list`, `initialize`,
`ping`, `resources/*` and `completion/complete` are free) and every
vault-scoped REST request made with a personal API key that answers below 400
(`Plugs.RequireInteractionsBudget`, 402 `limit_exceeded`). Not counted: the web
UI (Clerk), the plugin (device token, or an API key on a request carrying
`X-Plugin-Version`), sockets, and account/billing routes. From 75% of the cap
(45 of 60) every successful MCP result carries one extra text block with the
calls left and the reset time (`DailyBudget.near_cap_notice/1`), so the user
can be warned before the wall. `/billing/usage` reports `interactions`
(`used`, `limit`, `resets_at`) and `ai_searches` (`remaining`, `limit`,
`resets_at`; `used` stays null for shipped plugins). `ai_searches_per_day`
(Free 50) counts embed searches only, so a search spends from both.

MCP output never pitches an upgrade or links to checkout: the Anthropic and
OpenAI app directories bar tools that promote a product. State the limit and
the reset time only. The offer is made in the web app instead: its usage
banner names either daily limit once it is used up. The REST 402 keeps `upgrade_url`
(`LimitCopy.upgrade_url/0`); `McpErrorEnvelope` drops it. The web app still
reads `?src=mcp` and `?src=mcp_warn`, because old chats contain those links.

### `ai_searches_per_day` detail

One unit is spent per call to `Search.search/4` (the query embed is the cost; `Engram.DailyBudget` counts it).
Charged after the call, refusals are free, busy results are free.

| Action | Surface | Counts? |
|---|---|---|
| `search_notes` with `query` | MCP, REST, web, plugin | Yes, 1 per call (all vaults = still 1) |
| `search_notes` with `similar_to` | MCP | No for `ai_searches_per_day` (`Search.similar/4`, no query embed); yes for `interactions_per_day` |
| `search_notes` with no query (recent list, filters only) | MCP | No (`Search.filter_page/4`) |
| `search` (ChatGPT only, `mcp_search_fetch`) | MCP | Yes, 1 per call over all vaults; also 1 for `interactions_per_day` |
| `fetch` (ChatGPT only, `mcp_search_fetch`) | MCP | No for search; yes for `interactions_per_day`, 1 per part of a long note |
| `suggest_folder` (retired, still callable) | MCP | Yes |
| `create_note` / `write_note` with no folder (auto-placement) | MCP | Yes, charged; on a spent budget the note lands in the default folder, the write still succeeds |
| `read_notes`, `list_folder`, `list_properties` | MCP | No for search; yes for `interactions_per_day` |
| `list_vaults` | MCP | No for either (session opener, never refused) |
| `mention_notes` (ChatGPT's @ picker, `mcp_mentions`) | MCP | No for either, and not in `mcp_tool_calls_per_min`: one call per keystroke. Bounded at 30 per 10 s, shared with `completion/complete` |
| `get_account` (ChatGPT's account label, `mcp_profile`) | MCP | No for either |
| All write, edit, rename, delete, restore tools | MCP | No |
| Reads and writes over REST, sockets, plugin sync | all | No for search; REST with a non-plugin API key spends `interactions_per_day` |

Refusal copy: `DailyBudget.message/2` (MCP, says the cap, the 00:00 UTC
reset, what still works) and `LimitResponse.halt/5` (REST 402, `limit_key`).
Free users send "search was rejected while reads still worked" feedback when
the copy says less than this.

## Why

- **A connection costs nothing.** An idle OAuth grant or key is a row. What
  costs money is retrieval (Voyage embed + Qdrant), which the
  `ai_searches_per_day` meter already charges at the cost site, for every
  transport and credential (#1527 is why it lives there and not in a plug).
- **The MCP connection cap broke reconnects.** Free had 1 MCP connection. A
  connector whose grant died (the refresh failures #1974 is about) could not
  be re-authorized: the new consent counted against the cap held by the
  dead grant and got a 402. The user saw "upgrade" for a bug of ours.
- **Pro-only API keys pushed users onto broken paths.** An API key is the
  fallback for MCP clients whose OAuth flow is broken (Muse, key-oriented
  clients). Gating it to Pro removed the fallback exactly where OAuth
  failed most.
- **Gating by credential is leaky anyway.** `RequireApiWriteEnabled` was
  never mirrored on sockets (`ChannelGate` documented the open write gap),
  and MCP-over-OAuth was never gated at all. One meter at the cost site has
  no such bypasses.

## Removing a limit key is upgrade-safe

`mcp_connections_cap` and `api_write_enabled` were deleted with **no data
migration**. `Billing.effective_limit/2` looks up only the key it was asked
for (override → env → plan → default), so a leftover `user_limit_overrides`
row, a `plans.limits` JSON key or an `ENGRAM_<TIER>_<KEY>` env var naming a
removed key is never read, and `Billing.capabilities/1` iterates the
catalog, not the rows. Pinned by
`test/engram/billing/capabilities_test.exs` ("a leftover override row for a
removed key is inert") and `api_key_all_tiers_test.exs`.

The trap that DOES apply (see `self-host-capability-polarity.md`) is a
RENAME of a key whose restrictive value lives in override rows; a deletion
whose restriction is meant to vanish has nothing to preserve.

## Where the old gates were

Removed in #1974: `EngramWeb.Plugs.RequireApiWriteEnabled`,
`EngramWeb.Plugs.EnforcePatCreation` (key minting), the MCP branch of
`EnforceConnectionCap`, `caps.mcp_connections` / `caps.api_write_enabled` /
`current_connections.mcp` in `/billing/status`, and the frontend upsells
that read them.

## Paged list endpoints
`GET /api/folders/list`, `GET /api/folders/:id/notes`, `GET /api/attachments` and MCP
`list_folder` return one keyset page (`Engram.Pager`) plus `next_cursor` and
`truncated` (true while `next_cursor` is not null). Params: `cursor`, `limit`.
Defaults: REST 500, MCP 200; hard max 1,000 (`Engram.Batch`). Rows come in **id order**,
not title; a client that wants title order sorts the concatenated pages. A client that
sends no cursor gets the first page only, so it must read `truncated`. Cursors are
signed, bound to user, vault and (for folder notes) folder, and never expire. A bad
cursor is `400 invalid_cursor`. MCP lists attachments, then subfolders, then notes under one
cursor, and ends a page early at `Engram.MCP.Page.max_bytes/0`.
`GET /api/sync/quiescence` reads at most `Batch.quiescence_cap` pending checkpoints; past
it `checkpoints_capped` is true and `pending_checkpoints` is at least 1 (never "quiet").
