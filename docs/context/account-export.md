# Account export

Settings > Account > Export: one zip per vault with every live note and file,
decrypted, at the path the app shows. `Engram.Accounts.Export` is the context,
`Engram.Workers.AccountExport` the job. Issue #480.

## Switching it on

| Where | Needs |
|---|---|
| SaaS | the `account_export` service flag (flags-only, default OFF) AND `STORAGE_EXPORT_BUCKET` |
| Self-host | `ACCOUNT_EXPORT_ENABLED=true`; the bucket is optional |

`Export.enabled?/0` is the only gate. On SaaS it refuses without the bucket of
its own: the attachments bucket is versioned and keeps deleted versions for
weeks, so an export "deleted" there would still exist.

Off hides the UI, 404s the endpoints and fails a running export at its next
part, which costs the user no quota.

## Rolling back to a release before this feature

That release ignores the flag. It would run a queued job with the old streamer
(encrypted note bodies, written to the attachments bucket, marked `:ready`), and
its sweep ignores an archive's `"bucket"`: it deletes from the wrong bucket, is
told `:ok`, and clears the row while the zip stays. So, in this order:

1. Turn `account_export` off. A running export stops at its next part.
2. Wait until no `account_exports` row is `pending` or `running` and no
   `AccountExport` or `PurgeExports` job is unfinished. A job waiting for its
   next attempt can take 40 minutes to notice the switch.
3. Wait until no row names an archive or an upload (`s3_keys` and
   `s3_upload_ids` empty): up to 3 days, or set `expires_at` to now and let the
   hourly `ExportExpirySweep` delete them.
4. Roll back.

## The export bucket

Private (all public access blocked), default encryption on, versioning OFF.
Backstop lifecycle rules: expire objects after 4 days, abort incomplete
multipart uploads after 1 day. No CORS: the browser follows a presigned link,
it does not `fetch` it. The web and the worker task both need the variable and
`PutObject`, `GetObject`, `DeleteObject`, `AbortMultipartUpload`,
`ListMultipartUploadParts` on the objects and `ListBucket` on the bucket.

## What is easy to break

- **The row is the job's memory.** `s3_upload_ids` is saved right after an
  upload opens and `s3_keys` right after a zip is finished. A restarted job
  aborts the first and skips the vaults in the second. A vault cut half way
  starts over. An entry leaves the row only once it is really deleted
  (`Store.purge/2`): an upload that cannot be aborted stays on it, also when the
  export becomes `:ready`, and the hourly sweep tries again.
- **"No such upload" may mean "completed".** A job killed between completing an
  upload and saving it leaves an archive the row does not list, so
  `Store.abort/2` then deletes the object. Not when a finished archive of the
  row has the same key: a vault that starts over is written under its old key.
- **Deleting the account deletes the row too.** `Lifecycle.hard_delete/2` first
  deletes what the rows name, in the bucket each entry names, plus the user's
  prefix. What is left goes to a `PurgeExports` job inserted in the delete's own
  transaction. Its args hold bucket, key and upload id, all built from ids.
- **A prefix delete can be partial.** S3 answers 200 and lists the failed keys.
  `delete_prefix` then returns `{:error, {:delete_incomplete, n}}`, for every
  caller; `delete_many/1` still returns the count.
- **An outage is not "unreadable".** Storage trouble raises `InterruptedError`
  and the job retries; only the last attempt turns it into a line in
  `EXPORT-WARNINGS.txt`. A database error never becomes a warning.
- **A key that does not load is never a warning**, on the last attempt either:
  that one fails the export. The readers report it as damage or a nil path, so
  `Contents.key_fault/1` asks for the key itself, per page and per failure.
- **A key rotation** in progress snoozes the job for 60 s, checked at the start
  and per page.
- **A failed export is final.** A late retry of it must not produce a second
  export next to a newer one.
- **Quota** counts an export that was downloaded, or can still be. Failed,
  empty and expired-unseen exports are free.
- **Never log or store** a vault name, path, key or URL. Vault names are
  decrypted for the API response and stay out of the download's file name,
  which is part of the presigned URL.

## Attempts and zip layout

- 5 attempts, 5, 10, 20 and 40 minutes apart. Until the last one the export
  shows as being made and a new one is refused. A waiting job is not
  "abandoned": the sweep fails a row only when its job is gone.
- An attempt stops by itself after 50 of its 55 minutes. There is one export
  slot per node, so: if it finished a vault, it goes on a minute later, behind
  whoever waits. If not, the export fails as `too_large`, which Settings says.
  That costs no quota, but the user can ask again only after 24 hours.
- Images, video, audio, PDF and archives are stored without deflate
  (`MimeWhitelist.compressed?/1`), the rest is deflated.
- `Export.Estimate` is the one size estimate, for the plan cap and for the zip
  layout. zip64 is used only past the estimate, or for the one vault whose plain
  zip outgrew its limit: that attempt marks the row (`error_reason`
  `needs_zip64`) and starts again. 7-Zip shows "Headers Error" on a zip64 one
  although its files extract fine.

## Limits

- A vault that takes longer than 50 minutes cannot be exported, and it fails the
  whole export: the zips already made of the account's other vaults go too.
- After a deploy kills a job, Lifeline restarts it within the hour.
- A format-1 attachment is one sealed blob and is read whole.
- With Postgres storage, or a custom S3 endpoint without direct transfer, the
  zip is sent through the app and the browser holds it while saving.
