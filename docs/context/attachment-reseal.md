# Re-sealing format 1 attachments

_Last verified: 2026-12-25_

Format 1 seals a whole file under the user's DEK. Only the server may hold that
key, so every download of such a file goes through the server. Format 2 seals it
in segments under the file's own key, which a client may have, so it downloads
straight from storage. Nothing writes format 1 any more; this job moves the old
files over.

- One file: `Engram.Attachments.Reseal` (its moduledoc has the steps and what a
  concurrent edit, delete or key rotation does).
- The chain: `Engram.Workers.ResealAttachments`. The ledger:
  `Engram.DataMigrations.AttachmentReseal`.
- `content_hash`, `version`, `seq` and `updated_at` stay, and nothing is
  broadcast, so no device downloads a file again.

## Switches

| Key | Default | What |
|---|---|---|
| `attachment_reseal` | off | runs it |
| `attachment_reseal_scope` | `admins` | `admins`: only users with role `admin` (self-host) or `operator` (SaaS); `all`: everyone |
| `attachment_reseal_per_s` | 1 | files a second |
| `attachment_reseal_undo` | off | holds the re-seal and puts files back, hourly start |

The two on/off switches are read before every file, the scope every 20 files,
the pace once a minute. Turn it on for `admins`, check those files, then
set `all`. If the ledger had closed by then, `all` starts at the daily
re-check (10:00 UTC), not at once.

## Undo

The format 1 object is kept for 30 days after the swap, named by a row in
`attachment_reseals`. Until then `attachment_reseal_undo` puts a file back,
after opening the old object. A file cannot be put back once it was edited, its
row is gone, or the user's DEK was rotated: the hourly sweep then deletes the old
object at once, because after a rotation it must not outlive the retired key.
No old object expires by age while the undo is on.

The undo starts at minute 25 of the hour. While it is on, the ledger is held (no
pass, no stuck alert). Once files went back it is reopened, so turning the undo
off converts them again within the hour.

## Skipped files

A file is skipped, never repaired, when its bytes are missing or do not open, or
its size or hash is not what the row says. Each hop logs one warning per reason:
`attachment reseal skipped files` with `reason_label` and `total_count`. A
missing file here does not log the paging "Attachment blob missing for live
row" line.

`hash_mismatch` can also mean the user's DEK was rotated since the file was
written: `content_hash` is keyed on the DEK of that time.
