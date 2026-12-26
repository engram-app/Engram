# Refresh token rotation — reuse detection + leeway (as-built)

_Last verified: 2026-12-22_

Applies to the device-flow (`Engram.Auth.DeviceFlow`) and local-auth
(`Engram.Accounts`) refresh paths, which share `Engram.Auth.RefreshLeeway`. MCP
OAuth refresh (`Engram.OAuth`) has its own 60 s grace re-issue instead, with a
different shape (see `mcp-oauth.md`, "Refresh grace window"). Policy per RFC 9700 §4.14.2:
rotation plus reuse detection with family revocation, and a short leeway for
benign retries.

## As built

- **Schema** — `Engram.Auth.DeviceRefreshToken` has a `family_id :uuid` column
  required in the changeset. Each existing row was
  backfilled with its own fresh family.
- **`create_refresh_token/5`** (private, `device_flow.ex`) takes an optional
  `family_id`; `nil` mints a fresh uuid (new login), rotation inherits the old
  token's `family_id` to keep the lineage together.
- **`refresh_access_token/2`** (without a next token) looks up by hash where
  `expires_at > now` (regardless of `revoked_at`), then:
  - not found → `{:error, :invalid_refresh_token}`
  - active (`revoked_at` nil) → rotate: stamp `revoked_at`, issue child in same
    family.
  - revoked **within** leeway → benign retry: `issue_child` in same family, no
    re-revocation.
  - revoked **outside** leeway (or older token) → **reuse breach**:
    `invalidate_family/3` runs `delete_all where family_id == ^fid` and returns `{:error, :invalid_refresh_token}`. It
    **deletes** rather than `update_all` set `revoked_at` — a freshly-revoked
    current token would otherwise land *inside* the leeway and be misclassified
    as benign on next presentation. A `Logger.warning` records the breach
    (`family_id` + `user_id`) so the audit trail survives row deletion.
- **Leeway policy** — `Engram.Auth.RefreshLeeway` (`@seconds 30`,
  boundary-inclusive `within_window?/2`, used by `benign?/2`). The 2026-10-24 speed audit found 27 plugin
  users logged out by reuse detection in 7 days and proposed 60 s like MCP
  OAuth. Rejected for now (review of #2209): within the window this path
  mints a child with no successor-unused check, no revoke of the live
  successor and no cap, so a wider window widens an undetected family fork.
  Raise it together with porting MCP's checks into one shared module.
- **Reuse log** carries `seconds_since_revoked`: seconds = duplicate concurrent
  presentation, hours = a second device sharing a synced token or a rotation
  the client never persisted. `client_next` says what the client named
  as its next token (the lost-reply fix below): `none` = absent or malformed, a
  plugin older than 1.46.1. `unknown` = a token the server never stored: a fixed
  plugin NOW, but the reply may have been lost before it updated, or its save
  may have failed. `replaced` = a used-up token of the same sign-in, also a
  fixed plugin. One `unknown` proves no new cause; a second one for a user who
  signed in again on a fixed plugin does.
- **Tests** — `test/engram/auth/device_flow_test.exs` +
  `test/engram_web/controllers/device_auth_controller_test.exs` cover: normal
  rotation chain, reuse within leeway → ok, **reuse outside leeway → whole family
  revoked (the current valid token also rejected)**, the leeway boundary,
  expired-AND-revoked rejected, unknown token → invalid.

## Lost reply: the client chooses the next token (#3236)

Most reuse kills were not theft. The server rotated, the reply never reached
the plugin (sleep, dropped network), and the plugin later replayed the old
token past the leeway. 68 sign-outs in 14 days in prod (measured, 2026-12-22).

So the plugin makes its next token itself (`engram_rt_` + 32 random bytes,
unpadded url-safe base64), **saves it**, then sends
`{refresh_token: old, next_refresh_token: next}`. `refresh_access_token/2`
decides under the same per-user lock:

| `old` | `next` | Result |
|---|---|---|
| any | absent or malformed | as before the field existed (never a 400: plugins read it as a sign-out) |
| live | unknown | rotate; the child is stored under `next` |
| revoked | live, same family | **the repeat**: new access token, same `next`, nothing written, until cleanup deletes `old` (7 days) |
| unknown, or cleaned up (7 days) | any | refused, nothing changed: only `old` says whose request this is |
| revoked | unknown | the old rules: child under `next` inside the leeway, breach past it |
| live | stored, same family | the old rules for `old` alone: it rotates, the server mints the child |
| revoked | revoked, same family | the old rules for `old` alone |
| revoked | live but expired, same family | refused, nothing changed, nothing killed |
| any | another family or user, or `next == old` | refused, nothing changed, nothing killed |

`device_flow_test.exs` holds the full table: every state of `old` against every
state of `next` ("pair: old ..., next ...").

- **The theft check is not weaker.** `old` alone behaves as before and the
  leeway stays 30 s. The repeat needs `next`, and whoever holds `next` can
  already refresh with it.
- **`next` never identifies the owner.** Anyone with a copy of the settings can
  store a pending `next` in their own account. If an unknown `old` fell back to
  `next`'s owner, the device would be signed in to that account. The price: a
  device offline for more than 7 days with a lost reply signs in again.
- **A live `old` always rotates when `next` is from its own family.** A refusal
  leaves no trace, so a thief holding a live token and an older one could repeat
  the request until the device rotates, land inside the leeway and keep a
  branch of their own that no reuse ever exposes.
- **What the repeat does give away:** someone holding both tokens can ask again
  without rotating, so until `old` is cleaned up (7 days) they are only noticed
  if they ask again after the real device rotated `next`.
- Another user storing the same `next` first (unique index) is a refusal; the
  rotation is rolled back, so `old` stays live.
- `next` keeps its own 90-day expiry across repeats; the next real rotation
  starts a new one.
- `engram_prom_ex_reliability_auth_device_refresh_repeat_total{leeway}` counts
  repeats. `leeway="past"` is a sign-out that did not happen.
- Either deploy order is safe: an older server ignores the field and the plugin
  adopts whatever `refresh_token` the reply carries.

## Counting parallel refreshes (#2211)

A one-live-successor rule cannot tell two real clients that share one token
from a fork: both send the same requests. So its cost is counted first:

- `engram_prom_ex_reliability_auth_refresh_window_reuse_total{path,successor}`:
  a rotated token used again inside the window. `used` = a newer token of the
  family was already used. A plugin that names its next token repeats instead,
  and counts under `device_refresh_repeat_total`.
- `engram_prom_ex_reliability_auth_refresh_side_by_side_total{path}`: a live
  token rotated while a newer one of its family is live. The rule would refuse
  these. Mostly two clients on one sign-in, but one client that kept the older
  of two replies counts once, so read it as an upper bound on shared sign-ins,
  and as events, not sign-ins.

`test/engram/auth/refresh_window_test.exs` pins the cases that stay signed in
today: a shared settings file, browser tabs whose replies arrive out of order,
and ten restored tabs (more than MCP's cap of 5 re-issues).

## Revoke vs rotation (#2231)

Both rotation and every revoke stamp `revoked_at`, so the timestamp alone
cannot tell them apart. Disconnect and vault delete stamp `now`, which lands
inside the leeway: before #2231 the disconnected plugin's next refresh was
read as a benign retry and minted a live token. The predecessor of a token
revoked by logout-everywhere (epoch-0 sentinel) had the same hole: it was
rotated with a real timestamp seconds earlier.

`RefreshLeeway.benign?/2` now takes the token row and also requires its
family to hold an unrevoked token. A rotation leaves a live successor; a
revoke leaves none. That holds only because of the lock below.

- **Per-user lock.** `RefreshLeeway.lock_user!/1` (`pg_advisory_xact_lock`,
  transaction-scoped, raises outside a transaction) is taken first by every
  rotation (device refresh, `Accounts.consume_refresh_token/1`) and every
  revoke (`Connections.revoke_device_family/2`, `revoke_by_vault/2`,
  `Accounts.revoke_all_user_tokens/1`, `revoke_token_family/1`). Rotation
  re-reads and classifies the token under it, so a refresh that read the
  token live before a Disconnect can no longer mint a child the Disconnect
  never saw. Cost: one extra round trip per refresh (~2 ms on the loaded dev
  VM; a device refreshes every 15 min). Proven on real connections by
  `test/engram/device_refresh_race_test.exs`.
- A device token of a dead family is refused without deleting rows, so
  Disconnect stays idempotent and the swap cooldown still sees the revoke.
- `Accounts.revoke_all_user_tokens/1` (logout-everywhere, password reset,
  account delete) also revokes `device_refresh_tokens`, with the epoch
  sentinel (`RefreshLeeway.admin_revoked_at/0`).
- **Swap cooldown** (`Connections.most_recent_device_revoke/1`) counts only
  DEAD families, dated by their newest row, and skips the sentinel. Before,
  it took `max(revoked_at)` over all rows, so every rotation stamp put an
  active Free user "in cooldown" and `/link` refused a second device.
- Device refresh refuses deleted or suspended users (query joins `users`).
  **Suspend revokes nothing, by design**: the refusal is enough, and the rows
  survive so unsuspend restores the devices.
- MCP OAuth was never affected: a revoked row gets no grace there. It is NOT
  revoked by logout-everywhere (separate product call).

## Notes / gotchas

- `skip_tenant_check: true` is fine here — lookup is keyed on the 256-bit
  `token_hash`; issued tokens inherit `old_token.user_id`/`vault_id`, so a token
  can only mint tokens for its own owner. Family invalidation `delete_all` is
  scoped by `family_id`, also owner-bound (a family never crosses users).
- Concurrency: two concurrent refreshes of the same active token now
  serialize on `RefreshLeeway.lock_user!/1` (#2231); the second sees the
  first's rotation and takes the benign branch. Both succeed and fork into the
  same family; the unused branch ages out. The lock exists to stop a revoke
  racing a rotation, not the fork: as #2209 found with a `FOR UPDATE` row
  lock, serializing alone leaves the fork and every user-visible outcome the
  same. The real fix is MCP's
  successor-unused check and re-issue cap (#2211).
- Client (plugin) already: persists access token (PR #84), dedups concurrent
  refreshes via `inflightRefresh`, awaits rotation persistence before use.
