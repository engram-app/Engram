defmodule Mix.Tasks.Engram.ReverifyAttachments do
  @shortdoc "Re-verify direct-to-S3 attachments a verify gave up on"

  @moduledoc """
  Operator entry point for `Engram.Attachments.Verify.reverify/2` (#2896):
  after fixing the cause of a give-up (a missing IAM permission, an S3
  outage), sets the failed rows pending again with a fresh verify job.

  > Local / staging only: `Mix.Task` is unavailable in release containers.
  > In production use a remote console:
  > `bin/engram rpc 'Engram.Attachments.Verify.reverify({:user, "<ID>"})'`.

  ## Usage

      mix engram.reverify_attachments --attachment ID
      mix engram.reverify_attachments --user ID [--force]

  By default only give-up reasons (`s3_forbidden`, `s3_missing`,
  `retries_exhausted`) are re-verified. `--force` also takes the real
  verdicts (`open_failed`, `hash_mismatch`).

  Rows whose hash was made under an older DEK (a rotation since) are never
  re-verified: they are listed as "needs re-upload".

  ## Exit codes

  - `0` — done
  - `2` — a DEK rotation holds the user; nothing changed, retry later
  - `3` — no such attachment
  - `4` — no maintenance pool to look up an attachment's owner; use `--user`
  """

  use Mix.Task

  alias Engram.Attachments.Verify

  @switches [attachment: :string, user: :string, force: :boolean]

  @doc false
  def target(opts) do
    case Keyword.fetch(opts, :attachment) do
      {:ok, id} -> {:attachment, id}
      :error -> {:user, Keyword.fetch!(opts, :user)}
    end
  end

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    {opts, _, _} = OptionParser.parse(args, switches: @switches)

    case Verify.reverify(target(opts), force: Keyword.get(opts, :force, false)) do
      {:ok, %{requeued: requeued, needs_reupload: stale}} ->
        IO.puts("re-verify queued: #{length(requeued)}")
        Enum.each(stale, &IO.puts("needs re-upload: #{&1}"))

      {:error, :rotation_in_progress} ->
        IO.puts(:stderr, "ERROR: a DEK rotation holds this user; nothing changed")
        exit({:shutdown, 2})

      {:error, :not_found} ->
        IO.puts(:stderr, "ERROR: attachment not found")
        exit({:shutdown, 3})

      {:error, :tenancy_unsafe} ->
        IO.puts(:stderr, "ERROR: no maintenance pool to find the owner; pass --user")
        exit({:shutdown, 4})
    end
  end
end
