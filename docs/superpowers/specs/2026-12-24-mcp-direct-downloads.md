# MCP direct downloads (design spec)

_2026-12-24. Approved by Todd 2026-12-24: short-lived unencrypted copies in
the private staging bucket, deleted soon after. Ships with the code, behind
the default-off flag `mcp_direct_downloads`. Companion of
`2026-12-18-mcp-direct-uploads.md`, which made uploads direct._

## 1. Goal

An MCP agent downloads an attachment straight from S3; the bytes never cross
the ALB or a web task. Stored files are sealed and the agent holds no key, so
it cannot read the stored object. A worker decrypts the file into a random
key of the staging bucket and the agent gets a presigned GET of that copy.

Code: `Engram.Attachments.DownloadCopies` (life cycle),
`Engram.Workers.CopyAttachment`, `Engram.Workers.DropDownloadCopy`, table
`attachment_download_copies`.

## 2. Decisions

| # | Decision | Why |
|---|---|---|
| D1 | **A worker decrypts, never a web node.** Own queue `attachment_copy`, 2 per worker node. | The point of the change. An agent waits, so it must not queue behind a v3 seal. One copy at a time per user (a second waits as `scheduled`, holding no slot), so nobody takes both. |
| D2 | **One decrypt path**: `Attachments.load_content/3`, which every download uses (formats 1, 2, 3), written out through the export archive writer (`Accounts.Export.Store`). | No second reader to keep right. v2 and v3 hold one 8 MiB segment plus one part. |
| D3 | **Format 1 files over 32 MiB stay on the server route.** | v1 is one sealed blob, opened whole: memory is not bounded by a segment. |
| D4 | **The call waits up to 8 s, then answers `attachment_preparing`** with a retry time (5 to 60 s by size). `get_attachment_download_target` runs outside the MCP request transaction, or the worker could not see its job. `read_notes` is one transaction, so it queues the copy and answers "preparing" at once. A request inside any transaction never sleeps. | Most files are ready within the wait. An error result, because the tool's output schema requires `url` and strict clients refuse a success without it. |
| D5 | **A copy is reused for 1 h.** Each answer signs a fresh 600 s URL and moves the delete to its expiry plus 5 min. | A repeat download costs no decrypt. The bound keeps plaintext from living on through polling: about 75 min at most. |
| D6 | **The version is the row's `storage_key`**, fresh on every write and kept by a move. A copy matches only the key the row has now, at request and again at job time. | An overwritten file is never served from an old copy. |
| D7 | **Budget per user, rolling hour: 20 GiB and 600 copies; 20 in the making at once.** Past the hour's budget the server route answers; past 20 the agent is told to wait. | Same byte budget as direct uploads. Never an outage, only the old path. |
| D8 | **The URL has no file name.** `response-content-disposition=attachment`, the stored content type (octet-stream when malformed), `private, no-store`. | Signed query values reach S3 access logs, and names are encrypted at rest. The tool result already gives the path. |
| D9 | **The server route is the fallback everywhere**: flag off, no staging bucket (self-host), an empty file, a file still being verified, over 20 GiB, a copy that failed in the last 5 min, no free slot (the oldest due job has waited over 5 s), or a copy that has waited 60 s for the user's own earlier one. Each direct answer also names it. | Some sandboxes cannot reach the storage host. |
| D10 | **The published `get_attachment_download_target` schema and fields do not change**; the fallback, the expiry and "send no authorization header" are in its text. `read_notes` also returns them as fields. | ChatGPT holds the published tool list, and strict clients check replies against it. |

## 3. Life of a copy

1. The tool authorizes the vault as today and loads the live row.
2. Under the user's advisory lock it finds the live copy for (attachment,
   `storage_key`), or inserts a row, its copy job and a delete job at the
   deadline, in one transaction. The file's row is read again under the lock,
   so a request that raced an overwrite serves the new version.
3. The job re-reads row, owner and vault under the tenant, checks the version
   and the verify state, streams the file into one multipart upload, checks
   the byte count and marks the copy ready.
4. The next poll signs the URL.
5. The delete job marks the row dropped, deletes the bytes, then clears
   `object_key`. A later URL makes it snooze to the new time.

`object_key` means "plaintext may exist". It is written before the upload
opens and cleared only after storage confirmed the delete.

### Who deletes

| Event | How soon |
|---|---|
| Last URL expired | 5 min later |
| File deleted, singly or in a batch; vault deleted | A job queued in the delete's own transaction |
| File overwritten | At the next request for it, else at the copy's expiry |
| Vault purge, account delete | Inline before the rows cascade; account delete also wipes the user's whole staging prefix |
| A delete job that never succeeded | Hourly `AttachmentUploadExpiry` sweep |
| Everything above failed | The bucket's 1-day lifecycle rule |

## 4. Threat model

| Threat | Answer |
|---|---|
| Guessing a copy | 256 random bits in the key; the bucket is private and lists for nobody outside. |
| A leaked URL | A bearer link to one version of one file for at most 10 min. The text tells the agent not to share it. Revoking a session does not kill a URL already issued; deleting the file does, once its job ran. |
| Another tenant's file | The request authorizes the vault. The job re-checks owner, vault and row under RLS and never trusts its args beyond ids. The table is FORCE RLS. |
| Keys or URLs in logs | Job args are ids and a size. The key is a redacted schema field. Storage errors pass `safe_reason` before they reach Oban or a log. |
| Script in a stored file | Forced download, served from the storage origin where we have no session. S3 cannot add `nosniff` to a presigned GET. |
| Reading uploaded parts | The bucket policy keeps refusing presigned GETs outside `*/downloads/*`; a lint allows one GET signing site in the code. |
| Plaintext left behind | Section 3, plus the metric in section 6. |

**What is weaker than before**: for up to about 75 min a requested file exists
in S3 without our own encryption, under the bucket's server-side encryption
only. Someone with S3 read on that bucket can read it in that time. This is
the accepted trade.

## 5. Failure cases

| Case | Result |
|---|---|
| Worker killed mid-copy | Oban retries, aborts the old upload and starts over. |
| Crash or timeout on the last attempt | The job is discarded; the next request finds no unfinished job, ends the copy and names the server route. |
| Copy dropped while the job writes | The job stops at the next segment. If it had already finished the object, it restores the pointer and deletes it. |
| Vault or account purged while the job writes | The row is gone; the job deletes its own object. |
| Two runs of one copy (rescued job) | Same key and same bytes; "ready" is set once. A run only ever aborts uploads, never deletes the object, unless the copy was dropped. |
| Storage down | 4 attempts over about 15 s, then the copy ends and the server route answers for 5 min. |
| Stored object missing | Ends at once; the server route reports it as it does today. |
| Read slots busy, key rotation | An error like any other: retried. |
| No worker running, or every slot busy | The server route, once the oldest due job has waited 5 s. |
| Flag turned off | New answers use the server route at once. Live copies still expire. |

## 6. Telemetry

`attachment_download_target_total{result}`, `attachment_download_copy_total`
and `_bytes_total{result}`, `attachment_download_copy_lifetime_seconds`, and
`attachment_download_copy_age_seconds`: the oldest copy whose bytes may still
exist, set hourly. **Alert past 7200 s.**

## 7. Before the flag goes on (engram-infra)

1. `service_flags/schema.json`: add `"mcp_direct_downloads": {"type": "boolean"}`.
2. Staging bucket policy: `DenyPresignedReads` refuses every presigned GET
   today. Narrow it to everything except `<bucket>/*/downloads/*`. The 600 s
   signature age limit already matches our URLs.
3. The alert of section 6.

Then flip staging, download one file of each format, and check the copy is
gone 15 min later. Until step 2 is applied every direct URL answers 403.

## 8. Rollback order

Before rolling back to a release without this feature, with the flag on: turn
the flag off, wait 80 min, then roll back. The older release has neither the
delete job nor the sweep, so copies still live then would stay until the
bucket's 1-day rule.
