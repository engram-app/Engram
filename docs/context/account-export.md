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
  starts over.
- **"No such upload" may mean "completed".** A job killed between completing an
  upload and saving it leaves an archive the row does not list, so
  `Store.abort/1` then deletes the object.
- **An outage is not "unreadable".** Storage or key-service trouble raises
  `InterruptedError` and the job retries; only the last attempt turns it into a
  line in `EXPORT-WARNINGS.txt`. A database error never becomes a warning.
- **Quota** counts an export that was downloaded, or can still be. Failed,
  empty and expired-unseen exports are free.
- **Never log or store** a vault name, path, key or URL. Vault names are
  decrypted for the API response and stay out of the download's file name,
  which is part of the presigned URL.

## Limits

- One attempt runs at most 55 minutes, so a single vault that takes longer than
  that never finishes. After a deploy kills a job, Lifeline restarts it within
  the hour.
- A format-1 attachment is one sealed blob and is read whole.
- With Postgres storage, or a custom S3 endpoint without direct transfer, the
  zip is sent through the app and the browser holds it while saving.
