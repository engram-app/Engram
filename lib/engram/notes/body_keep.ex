defmodule Engram.Notes.BodyKeep do
  @moduledoc """
  Puts every stored note body (`note_bodies.content_ct`) that is not proven to
  be what the CRDT state projects into version history, encrypted as it is
  (`Engram.Notes.DriftedBody`), so deleting the stored bodies (#3035) never
  rests on having classified a difference correctly. It changes no note: no
  text, seq, state or timestamp, and starts no room or job.

  ## What is copied

  Every note, live and trashed, is met once in id order. `equal` only when the
  state alone projects the stored text, line endings and the spelling of an
  empty board aside. Everything else with a text is copied, with `why`
  (`DriftedBody.judge/3`): a difference of any kind, JSON or YAML formatting
  included, no state, no path, a file type whose state is not its text, or a
  state that cannot be derived.

  ## When a copy counts

  Only once it was read back, after its commit, and its text hashes to the
  stored body's (`Revisions.drift_copy_reads?/4`; from storage once it moved
  there). A note already holding such a copy is `already_saved`, so a second
  run writes nothing. `not_saved` counts every note whose old text is in no
  copy, by `not_saved_why`, and logs its hashed id. Each still needs its
  stored body:

    * `full`: it holds `Revisions.max_drift_copies/0` copies; none is dropped,
    * `unreadable`: the stored body does not decrypt,
    * `unverified`: the copy did not read back,
    * `failed`, `rotating` (a key rotation), `moving` (saved again on every
      try), `owner_missing`, `not_found`, `error`: run it again.

  The stored bodies are covered when a `dry_run` after an `on` run ends with
  `would_save` and `not_saved` 0.

  A key rotation refuses a user who holds a copy (`:drift_copies_held`, until
  #1713), so each user copied for here is one more.

  ## Locks

  A note is compared without a lock. The copy then takes the vault seq lock,
  as saves do, checks that the row still holds what was compared, and commits:
  a save waits a moment or was first, and then the note is compared again.
  """
  import Ecto.Query

  alias Engram.Crypto
  alias Engram.Crypto.{HMAC, RotationInProgressError}
  alias Engram.Logger.Metadata
  alias Engram.Notes.{BodyShadow, DriftedBody, Note, NoteScan, Revisions}
  alias Engram.{Repo, Vaults}

  require Logger

  @label "body keep"
  @batch 100
  @pause_ms 50
  @tries 3
  @max_logged 200
  @counts ~w(met empty equal would_save saved already_saved not_saved gone)a

  @type count ::
          :met | :empty | :equal | :would_save | :saved | :already_saved | :not_saved | :gone

  @doc "The counts of a run: the keys of its snapshot, as strings there (JSON)."
  @spec counts() :: [count(), ...]
  def counts, do: @counts

  @doc "The snapshot of a run that has met nothing."
  @spec new() :: map()
  def new do
    Map.merge(Map.new(@counts, &{to_string(&1), 0}), %{
      "last_id" => nil,
      "why" => %{},
      "not_saved_why" => %{}
    })
  end

  @doc """
  One hop: walks on from `snapshot` and returns the new one, a small JSON map
  of counts plus the raw `last_id` (to store, never to log). `:walked`: past
  the last note. `:dry_run` writes nothing. Options: `user_id:`, `batch:`,
  `pause_ms:` and those of `NoteScan.hold/3`.
  """
  @spec advance(map(), :dry_run | :on, keyword()) ::
          {:walked | :stopped, map()} | {:error, :no_maintenance_repo}
  def advance(snapshot, mode, opts \\ []) when mode in [:dry_run, :on] do
    with :ok <- NoteScan.guard() do
      :ok = BodyShadow.skip_in_this_process()
      walk(snapshot, mode, opts)
    end
  end

  defp walk(acc, mode, opts) do
    if NoteScan.asked?(opts, :continue?, true) and NoteScan.hold(opts, @label) == :ok do
      case acc |> page(opts) |> Enum.reduce_while(:end, &step(&1, &2, acc, mode, opts)) do
        :end ->
          {:walked, acc}

        {:stopped, acc} ->
          {:stopped, acc}

        {:page_done, acc} ->
          Process.sleep(Keyword.get(opts, :pause_ms, @pause_ms))
          walk(acc, mode, opts)
      end
    else
      {:stopped, acc}
    end
  end

  # `last_id` moves with every note, so stopping inside a page loses nothing.
  defp step(row, :end, acc, mode, opts), do: step(row, {:page_done, acc}, acc, mode, opts)

  defp step({user, vault, id}, {:page_done, acc}, _start, mode, opts) do
    acc = tally(acc, id, outcome(user, vault, id, mode))
    if NoteScan.go_on?(opts), do: {:cont, {:page_done, acc}}, else: {:halt, {:stopped, acc}}
  end

  defp page(acc, opts) do
    from(n in Note,
      where: n.kind == "note",
      order_by: n.id,
      limit: ^NoteScan.positive(opts, :batch, @batch),
      select: {n.user_id, n.vault_id, n.id}
    )
    |> after_id(acc["last_id"])
    |> of_user(opts[:user_id])
    |> NoteScan.owned()
  end

  defp after_id(query, nil), do: query
  defp after_id(query, id), do: where(query, [n], n.id > ^id)

  defp of_user(query, nil), do: query
  defp of_user(query, id), do: where(query, [n], n.user_id == ^id)

  defp tally(acc, id, outcome) do
    {count, whys, why} =
      case outcome do
        {:not_saved, why} -> {"not_saved", "not_saved_why", why}
        {count, why} -> {to_string(count), "why", why}
        count -> {to_string(count), nil, nil}
      end

    if count == "not_saved" and acc["not_saved"] < @max_logged, do: warn(id, why)

    acc = acc |> Map.put("last_id", id) |> bump("met") |> bump(count)
    if whys, do: Map.update!(acc, whys, &bump(&1, to_string(why))), else: acc
  end

  defp bump(map, key), do: Map.update(map, key, 1, &(&1 + 1))

  defp warn(id, why) do
    Logger.warning(
      "body keep not saved",
      Metadata.with_category(:warning, :data, note_hmac: HMAC.hash_id(id), reason: why)
    )
  end

  # One bad note is counted and the run goes on.
  defp outcome(user, vault, id, mode) do
    case NoteScan.safe(fn -> note(user, vault, id, mode, @tries) end) do
      {:error, reason} -> if NoteScan.gone?(id), do: :gone, else: {:not_saved, label(reason)}
      outcome -> outcome
    end
  end

  # Never a term that could carry more than a name.
  defp label(reason) when is_atom(reason), do: reason
  defp label(_reason), do: :error

  defp note(_user, _vault, _id, _mode, 0), do: {:not_saved, :moving}

  defp note(user, vault, id, mode, tries) do
    with %Note{} = note <- NoteScan.read_note(user, vault, id),
         {:ok, key} <- Crypto.dek_content_hash_key(user),
         {why, {:keep, _, hash} = verdict} <-
           DriftedBody.judge(note, user, key) do
      reads? = fn -> Revisions.drift_copy_reads?(user, id, hash, key) end

      cond do
        reads?.() ->
          {:already_saved, why}

        mode == :dry_run ->
          would_save(user, id, why)

        true ->
          user |> copy(note, verdict) |> copied(why, reads?) ||
            note(user, vault, id, mode, tries - 1)
      end
    end
  end

  defp would_save(user, id, why) do
    if Repo.with_tenant!(user.id, fn -> Revisions.drift_copies_full?(id) end),
      do: {:not_saved, :full},
      else: {:would_save, why}
  end

  defp copy(user, note, verdict) do
    Repo.with_tenant!(user.id, fn ->
      :ok = Vaults.lock_seq!(note.vault_id)
      if DriftedBody.unchanged?(note), do: DriftedBody.copy(verdict), else: :moved
    end)
  rescue
    RotationInProgressError -> :rotating
  end

  # nil: a save came first, compare again.
  defp copied(:moved, _why, _reads?), do: nil

  defp copied(result, why, reads?) when result in [:kept, :already],
    do: if(reads?.(), do: {:saved, why}, else: {:not_saved, :unverified})

  defp copied(result, _why, _reads?), do: {:not_saved, result}
end
