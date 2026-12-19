defmodule Engram.Workers.ImportRemoteAttachments do
  @moduledoc """
  Pulls the files of one ChatGPT import (`Engram.Attachments.RemoteImport.run/2`;
  spec `docs/superpowers/specs/2026-12-18-mcp-any-client-upload.md` section
  7.2). A thin shell: the logic is `RemoteImport`'s.

  Args are `link_id` and `user_id` only: the source URLs stay sealed on the
  `upload_links` row and never reach `oban_jobs`, a log line or telemetry.

    * Queue `attachment_import`, 2 per worker node: pulls are network bound
      and stay off the v3 lane, so they never starve seals.
    * Unique on `link_id` (`Engram.Jobs`), `executing` included: a re-run of
      the tool while the job is queued or running adds nothing, because the
      job re-reads the link's results before every file.
    * A waiting file (the open-session cap, the v3 budget or a busy lane)
      snoozes the job; a snooze does not spend an attempt's budget.
    * `timeout/1` is `Engram.Jobs.longest_timeout/0`; the per-file deadline
      is clamped below it (`RemoteFetch.max_deadline_ms/0`), so one file and
      its store always fit a run.
  """
  use Oban.Worker,
    queue: :attachment_import,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Attachments.RemoteImport

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}),
    do: Engram.Jobs.capped_backoff(30, attempt - 1, 600, 0.1)

  @impl Oban.Worker
  def timeout(_job), do: Engram.Jobs.longest_timeout()

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: RemoteImport.run(args)
end
