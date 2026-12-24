defmodule Engram.Workers.SealAttachment do
  @moduledoc """
  Seals one staged (MCP) upload to format v3 (`Engram.Attachments.Seal.run/1`;
  spec `docs/superpowers/specs/2026-12-18-mcp-direct-uploads.md` section 5).
  A thin shell: the logic is `Engram.Attachments.Seal`'s.

  A file up to `BodyLimits.max_bytes` (`Uploads.small_staged?/1`) runs on
  `attachment_seal_small`, 2 per worker node, and is read back before its row
  is committed: large files never delay it and a reader never sees it pending.

  A larger one is on queue `attachment_verify_v3`, beside v3 verifies: `VerifyLane`'s
  backpressure sums this job's `size_bytes` arg, and the lane's limit bounds
  how many seals and verifies run per node. Inserted by the staged complete
  in its own transaction (`Seal.job/1`: args `upload_id`, `user_id`,
  `vault_id`, `size_bytes`).

    * Unique on `upload_id` (`Engram.Jobs`), `executing` included, no window.
    * `max_attempts: 5`; a retry restarts from segment 0 (sealed nonces are
      random, so a partial final upload cannot be resumed), or from the
      commit once the sealed object was assembled. The last failed attempt
      ends the session `failed` and deletes its staging object
      (`Seal.give_up/1`).
    * `timeout/1`: #{2} x `VerifyAttachment.timeout_ms/1` (compressing costs
      more than inflating), 14 minutes at 20 GiB, under Lifeline's 60.
    * A snooze (a rotation holding the user) is 60 s, capped at #{10}.
  """
  use Oban.Worker,
    queue: :attachment_verify_v3,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Attachments.Seal
  alias Engram.Workers.VerifyAttachment

  # Seal time per byte against a verify's (compress + seal + digest versus
  # open + inflate + digest); confirmed by the PR's bench note.
  @seal_factor 2
  @snooze_s 60
  @snooze_cap 10

  @doc "The seal-to-verify time factor `timeout/1` applies."
  def seal_factor, do: @seal_factor

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}),
    do: Engram.Jobs.capped_backoff(30, attempt - 1, 600, 0.1)

  @impl Oban.Worker
  def timeout(%Oban.Job{args: args}),
    do: @seal_factor * VerifyAttachment.timeout_ms(args["size_bytes"])

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, attempt: attempt, max_attempts: max} = job) do
    case Seal.run(args) do
      {:snooze, reason} ->
        snooze(job, reason)

      {:error, _} = err when attempt >= max ->
        :ok = Seal.give_up(args)
        err

      other ->
        other
    end
  end

  defp snooze(%Oban.Job{meta: meta}, reason) do
    if Map.get(meta || %{}, "snoozed", 0) >= @snooze_cap,
      do: {:error, {:snooze_cap, reason}},
      else: {:snooze, @snooze_s}
  end
end
