# Context Doc: Qdrant payload indexes under strict mode

_Last verified: 2026-10-03_

## Status
Fixed (#1609). `ensure_collection/2` now reconciles missing payload indexes on every boot.

## Symptom
- Folder, tag, OKF `type` and date filters return a 400 from Qdrant Cloud.
- REST `/api/search` surfaces `{"error": "search_failed"}`; MCP `search_notes` says "Search unavailable."
- Unfiltered search works, so it looks intermittent or filter-specific.
- Staging (self-hosted Qdrant) does not enforce strict mode, so e2e cannot catch it. Only Qdrant Cloud (prod) does.

## Verified on prod (2026-09-11)
Qdrant 1.18.2, collection `engram_notes`:
- `strict_mode_config.enabled=true`, `unindexed_filtering_retrieve=false`: a filter on an un-indexed field is rejected, not slow.
- `payload_schema` held only `user_id, vault_id, note_id, path_hmac`.

## Root Cause
Until #1609, payload indexes were created only right after a FRESH collection create (the `{:ok, :created}` branch). Any field added to `@payload_index_fields` later (`type_hmac`, `fm_timestamp`, `fm_created`) never reached an already-existing collection. `folder_hmac` and `tags_hmac` were filtered on but never listed at all.

## Fix (#1609)
`ensure_collection/2` reads the collection first (`collection_info`) and creates it only on a 404. `ensure_payload_indexes/3` runs on both paths: `verify_collection_shape/2` returns the `payload_schema` keys of the read, and only the missing fields get a `PUT /collections/<col>/index?wait=true`. A fully indexed collection costs no extra requests. The whole call is memoised per node in `:persistent_term` (#1501), so this runs once per boot.

## Rule going forward
Any new filter key MUST be added to `@payload_index_fields` (keyword: equality/any-match) or `@integer_payload_index_fields` (range). It then self-heals on the next deploy. A filter key missing from both lists works on staging and 400s on prod.

## Checking prod (read-only)
1. Capture the key into a shell variable, never echo it: `KEY=$(./bin/sops-get prod qdrant_api_key --show)`. The script lives in the engram-infra repo (`bin/sops-get`), so run it from there.
2. `GET <QDRANT_URL>/collections/engram_notes` with header `api-key: $KEY`.
3. Read `.result.payload_schema` (which fields are indexed) and `.result.config.strict_mode_config`.

## Gotchas
- If the boot read of the collection fails (5xx, no connection), `ensure_collection/2` returns the error and creates nothing: on two servers with one down, a create gets no majority and the queued change can disturb later reads. The boot task retries. Nothing is memoised either for an error or for a 200 with no config (`:unverified`): caching it would strand the node without its indexes, which is #1609 itself. A node with no manage key treats an unreadable collection as `:unverified`.
- A missing index or a config drift still sends a collection change (index create, PATCH) while a server is down.
- A collection dropped or recreated out of band needs `forget_collection_memo/0`, or the node keeps skipping `ensure_collection`.
- Staging green says nothing about filters. Check prod `payload_schema` when a filter-only search fails.

## File Anchors
- `lib/engram/vector/qdrant.ex`: `@payload_index_fields`, `@integer_payload_index_fields`, `ensure_collection/2`, `ensure_payload_indexes/3`, `verify_collection_shape/2`
- `test/engram/vector/qdrant_collection_test.exs`
- `lib/engram_web/controllers/search_controller.ex` (`search_failed`), `lib/engram/mcp/handlers.ex` (`render_search/2`)

## References
- Issue #1609 (this fix), #626 (original index list), #1501 (per-node memo)
