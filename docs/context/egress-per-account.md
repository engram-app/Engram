# Context Doc: Reply bytes per account (egress meter)

_Last verified: 2026-12-08_

## Status
Built on `feat/account-bytes-meter`. Measures only; no cap, no throttle.

## What This Is
Who pulls how many bytes from us, per account, per UTC day and client class,
plus fleet totals by surface and an alert on heavy accounts. Built after the
2026-12 cost audit found one API-key script pulling about 3 GB a day of MCP
replies that nothing measured per account.

## Where things live
- `EngramWeb.EgressMeter`: handler on `[:bandit, :request, :stop]`, attached in
  `Engram.Application`. Every HTTP response (MCP, REST, sync, web) passes it.
- `Engram.Abuse.OriginStats.record_bytes/4`: ETS counter, flushed every 30 s
  into `client_origin_stats.resp_bytes` / `resp_body_bytes` (row per user, day,
  UA class; 30-day retention; `request_count` stays MCP tool calls only).
- `Engram.PromEx.Egress`: `engram_prom_ex_egress_bytes_total{surface}`,
  `..._body_bytes_total{surface}`, `..._heavy_accounts_total{class}`.
- Alert: Loki line `egress_heavy_account` (warning, `metadata_user_id_hmac`,
  `metadata_result_*`), fired once per multiple of `heavy_day_bytes/0` (2 GB)
  per account class and day.

## Which bytes are counted
- `bytes` = Bandit `resp_body_bytes`: the body as written to the socket, after
  compression. Excludes headers and TLS. That is the origin-to-Cloudflare leg
  AWS bills; Cloudflare's leg to the client is not measured here.
- `body_bytes` = uncompressed. A plug that gzips the body itself (the MCP gzip
  plug) must call `EngramWeb.EgressMeter.put_body_bytes(conn, original_size)`;
  without it the two sizes read equal for that reply. Bandit's own compression
  (self-host) reports `resp_uncompressed_body_bytes`, used automatically.
- WebSocket frames (plugin sync after the 101 upgrade) are NOT per account:
  only fleet totals in `EngramWeb.MeteredSerializer`.
- Not counted: the SaaS account export download (a presigned S3 URL, never passes Phoenix).

## Looking up a heavy account
The alert names the account by the telemetry HMAC (same as Tempo
`app.user_id`). Top accounts today, read-only on prod (`engram_audit_ro`;
the table has no RLS):

```sql
SELECT user_id, fingerprint_class, resp_bytes, resp_body_bytes, request_count
FROM client_origin_stats WHERE day = current_date
ORDER BY resp_bytes DESC LIMIT 20;
```

Match a hash to a row by recomputing `Engram.Crypto.HMAC.hash_user_id/1` with
the key from SOPS in memory, never printed.

## Gotchas
- Heavy reports are per class row, exact across nodes (the upsert's row lock).
  An account whose bytes are spread over several UA classes is reported only
  when one class passes the threshold.
- A hard crash loses up to 30 s of a node's counts (graceful stop flushes).
- Telemetry detaches a handler that raises, for good: keep the handler
  non-raising (`record_bytes/4` rescues a missing table).
