defmodule Engram.Workers.RecheckIndexDuplicates do
  @moduledoc """
  Runs a vault's index projection again once the notes it found at two paths
  have stood for `ProjectVaultIndex`'s grace period (#3216).

  Projection runs only when the index changes, and remembers what it saw in
  this node's memory. Without this job a deploy or a quiet vault starts the
  wait again, and in prod (2026-12-24) no vault got through it. The job brings
  the vault back on time and carries when each duplicate was first seen.

  Its own worker, not a delayed `ProjectVaultIndex` job: that one is unique per
  vault over pending jobs, so an hour-long wait in it would swallow every
  projection the vault's checkpoints ask for meanwhile.

  Args: `first_seen` is `%{note_id => [fingerprint, unix ms]}`. The fingerprint
  is an HMAC under the user's key and no path is stored, because
  `oban_jobs.args` is plain JSONB.
  """
  use Oban.Worker,
    queue: :crdt_checkpoint,
    max_attempts: 3,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Workers.ProjectVaultIndex

  @impl Oban.Worker
  def timeout(job), do: ProjectVaultIndex.timeout(job)

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    if ProjectVaultIndex.heal_enabled?(), do: ProjectVaultIndex.perform(job), else: :ok
  end
end
