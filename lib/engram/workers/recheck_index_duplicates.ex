defmodule Engram.Workers.RecheckIndexDuplicates do
  @moduledoc """
  Removes a note's extra index paths (#3216) once the same row path and index
  paths have stood for an hour. The wait is there because a rename shows as a
  second path until its `crdt_create` moves the row, and a device that loses
  its connection there can leave it for a while.

  A vault's pending job IS the record of when each duplicate was first seen.
  Every projection run brings it up to date (`remember/3`): a new duplicate is
  added, a resolved one dropped. So neither a deploy, a quiet vault nor another
  node restarts the wait (prod 2026-12-24: with the record in one node's memory
  nothing was ever healed), and a duplicate that resolves and comes back waits
  a new hour.

  It only removes index entries and never projects: it is started by a clock,
  not by a checkpoint, so the stored snapshot can be behind the live index by
  every rename since, and projecting it would move those notes back. It reads
  snapshot plus tail, which the live room writes on each change.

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

  import Ecto.Query, only: [from: 2]

  alias Engram.{Accounts, Crypto, Jobs, Notes, Repo}
  alias Engram.Crypto.RotationGate
  alias Engram.Logger.Metadata
  alias Engram.Notes.{CrdtIndexDoc, CrdtIndexPersistence, Enqueue}
  alias Engram.Workers.ProjectVaultIndex

  require Logger

  @grace_ms :timer.hours(1)
  # Past the grace, so the oldest sighting a job carries is old enough.
  @margin_ms :timer.minutes(1)
  # Sightings one job carries (~120 B each in `oban_jobs.args`), oldest first.
  # The rest are first dated once these are healed.
  @max_notes 500

  @doc "Kill switch for removing a note's extra index paths: `index_duplicate_heal`."
  @spec heal_enabled?() :: boolean()
  def heal_enabled?, do: Engram.ServiceConfig.get(:index_duplicate_heal, false) == true

  @impl Oban.Worker
  def timeout(job), do: ProjectVaultIndex.timeout(job)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id, "vault_id" => vault_id} = args}) do
    user = if heal_enabled?(), do: Accounts.get_user(user_id)

    cond do
      # Switched off, or purged meanwhile.
      is_nil(user) -> :ok
      RotationGate.check(user.id) == {:error, :rotation_in_progress} -> {:snooze, 30}
      true -> gated_heal(user, vault_id, Map.get(args, "first_seen", %{}))
    end
  end

  # A rotation can start after the check. The run repeats safely: what it
  # removed already is no duplicate any more.
  defp gated_heal(user, vault_id, first_seen) do
    case RotationGate.run(fn -> heal(user, vault_id, first_seen) end) do
      {:error, :rotation_in_progress} -> {:snooze, 30}
      result -> result
    end
  end

  @doc """
  Bring the vault's pending job in line with `duplicates` (`%{note_id =>
  [path]}`), what a projection run found: a duplicate it already dates keeps
  its date, any other starts now. A note with no entry at its row path is left
  out, since nothing says which path is right.
  """
  @spec remember(map(), String.t(), %{String.t() => [String.t()]}) :: :ok | {:error, term()}
  def remember(user, vault_id, duplicates) do
    with {:ok, prints} <- fingerprints(user, vault_id, duplicates),
         do: record(user, vault_id, prints)
  end

  # An error is returned, so Oban retries: nothing else would bring a quiet
  # vault back.
  defp heal(user, vault_id, first_seen) do
    with {:ok, doc} <- CrdtIndexPersistence.load_doc(user, vault_id),
         entries = doc |> Yex.Doc.get_map(CrdtIndexDoc.map_name()) |> Yex.Map.to_map(),
         {_kept, duplicates} = ProjectVaultIndex.split_duplicates(entries),
         {:ok, prints} <- fingerprints(user, vault_id, duplicates),
         {standing, waiting} = Map.split_with(prints, &stood?(&1, first_seen)),
         :ok <-
           Notes.dedupe_index(user, %{id: vault_id}, Map.take(duplicates, Map.keys(standing))) do
      report(user.id, vault_id, map_size(standing))
      record(user, vault_id, waiting)
    end
  end

  defp stood?({note_id, print}, first_seen) do
    case first_seen do
      %{^note_id => [^print, at]} -> now_ms() - at >= @grace_ms
      _ -> false
    end
  end

  # What the index step was ASKED to remove: it reads the rows again and skips
  # a note that moved in between. A vault is healed when later projection runs
  # report `duplicate_note_ids` 0.
  defp report(user_id, vault_id, healed) do
    ProjectVaultIndex.emit(:rechecked, %{duplicates_healed: healed})

    if healed > 0 do
      Logger.info(
        "vault index recheck removed the extra paths of #{healed} note(s)",
        Metadata.with_category(:info, :sync, user_id: user_id, vault_id: vault_id)
      )
    end

    :ok
  end

  # Covers the row's path and the whole path set, so a note that moved or got
  # another claim starts a new hour.
  defp fingerprints(_user, _vault_id, duplicates) when duplicates == %{}, do: {:ok, %{}}

  defp fingerprints(user, vault_id, duplicates) do
    with {:ok, notes} <-
           Notes.get_note_meta_by_ids(user, %{id: vault_id}, Map.keys(duplicates)),
         {:ok, key} <- Crypto.dek_filter_key(user) do
      {:ok,
       for {id, paths} <- duplicates, note = notes[id], note.path in paths, into: %{} do
         value = :erlang.term_to_binary({note.path, Enum.sort(paths)}, [:deterministic])
         {id, Base.encode64(Crypto.hmac_field(key, value))}
       end}
    end
  end

  defp record(user, vault_id, prints) do
    jobs = Jobs.unfinished_for_vault(__MODULE__, vault_id)
    now = now_ms()

    seen =
      prints
      |> Enum.map(fn {id, print} -> {id, [print, first_seen(jobs, id, print, now)]} end)
      |> Enum.sort_by(fn {_id, [_print, at]} -> at end)
      |> Enum.take(@max_notes)

    {running, pending} = Enum.split_with(jobs, &(&1.state == "executing"))

    # A running job that fails runs again with its stored args: a duplicate
    # that resolved must not keep its date there.
    Enum.each(running, fn job ->
      still = job |> sightings() |> Map.filter(fn {id, [print, _]} -> prints[id] == print end)
      put_sightings(job, still, ["executing"])
    end)

    put_pending(user, vault_id, pending, seen)
  end

  defp put_pending(_user, _vault_id, [], []), do: :ok

  defp put_pending(_user, _vault_id, pending, []) do
    ids = Enum.map(pending, & &1.id)

    {_deleted, _} =
      Repo.delete_all(
        from(j in Oban.Job, where: j.id in ^ids and j.state in ^Jobs.pending_states())
      )

    :ok
  end

  defp put_pending(user, vault_id, pending, [{_id, [_print, oldest]} | _] = seen) do
    first_seen = Map.new(seen)

    # Not one updated: none was waiting, or it started since it was read.
    # A failed insert is logged there; the next projection run dates it again.
    _ =
      if not Enum.any?(pending, &put_sightings(&1, first_seen, Jobs.pending_states())) do
        due = DateTime.from_unix!(oldest + @grace_ms + @margin_ms, :millisecond)
        args = %{user_id: user.id, vault_id: vault_id, first_seen: first_seen}
        Enqueue.enqueue(new(args, scheduled_at: due), "recheck_index_duplicates")
      end

    :ok
  end

  defp put_sightings(job, first_seen, states) do
    if sightings(job) == first_seen do
      true
    else
      args = Map.put(job.args, "first_seen", first_seen)
      query = from(j in Oban.Job, where: j.id == ^job.id and j.state in ^states)
      {updated, _} = Repo.update_all(query, set: [args: args])
      updated == 1
    end
  end

  defp first_seen(jobs, id, print, now) do
    for(job <- jobs, [^print, at] <- [sightings(job)[id]], do: at) |> Enum.min(fn -> now end)
  end

  defp sightings(job), do: Map.get(job.args, "first_seen", %{})

  defp now_ms, do: System.system_time(:millisecond)
end
