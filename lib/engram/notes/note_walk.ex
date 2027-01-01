defmodule Engram.Notes.NoteWalk do
  @moduledoc """
  A walk over every note, live and trashed, trashed vaults included, that
  does one thing to each and counts what became of it
  (`Engram.Notes.BodyKeep`, `Engram.Notes.BodyStampBackfill`).

  Notes are met once in id order, in pages read on the maintenance pool,
  behind the pressure gate. The state between two hops is a snapshot: a small
  JSON map of counts, counts by reason, and the raw `last_id` (to store, never
  to log). `last_id` moves with every note, so a stop inside a page loses
  nothing. One bad note is counted and the walk goes on.

  A walk is a module with this behaviour; `Engram.Notes.NoteRun` runs one by
  flag.
  """
  import Ecto.Query

  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.Notes.{Note, NoteScan}

  require Logger

  @batch 100
  @pause_ms 50
  @max_logged 200

  @typedoc """
  `counts`: every count, `:met` and `:gone` among them. `failed`: the one of a
  note that could not be handled; its first #{@max_logged} notes are logged as
  `<label> <failed_line>` with the hashed id. `whys`: the tally that keeps a
  count's reasons. Each name must be an allowed log metadata key.
  """
  @type spec :: %{
          label: String.t(),
          counts: [atom(), ...],
          failed: atom(),
          failed_line: String.t(),
          whys: %{atom() => atom()}
        }

  @typedoc "A count, one with its reason, an error, or `:stopped`: the note was not handled."
  @type outcome :: atom() | {atom(), atom()} | {:error, term()} | :stopped

  @type result :: {:walked | :stopped, map()} | {:error, :no_maintenance_repo}

  @callback spec() :: spec()
  @callback advance(snapshot :: map(), mode :: :dry_run | :on, opts :: keyword()) :: result()

  @doc "The reason tallies of `spec`."
  @spec tallies(spec()) :: [atom()]
  def tallies(spec), do: spec.whys |> Map.values() |> Enum.uniq() |> Enum.sort()

  @doc "The snapshot of a walk that has met nothing."
  @spec new(spec()) :: map()
  def new(spec) do
    Map.new(spec.counts, &{to_string(&1), 0})
    |> Map.merge(Map.new(tallies(spec), &{to_string(&1), %{}}))
    |> Map.put("last_id", nil)
  end

  @doc """
  One hop: walks on from `snapshot`, calling `fun.(user, vault, id)` for each
  note, and returns the new snapshot. `:walked`: past the last note. Options:
  `user_id:`, `batch:`, `pause_ms:` and those of `NoteScan.hold/3`.
  """
  @spec advance(spec(), map(), (term(), term(), Ecto.UUID.t() -> outcome()), keyword()) ::
          result()
  def advance(spec, snapshot, fun, opts) do
    with :ok <- NoteScan.guard(), do: walk(snapshot, spec, fun, opts)
  end

  defp walk(acc, spec, fun, opts) do
    if NoteScan.asked?(opts, :continue?, true) and NoteScan.hold(opts, spec.label) == :ok do
      case acc |> page(opts) |> Enum.reduce_while(:end, &step(&1, &2, acc, spec, fun, opts)) do
        :end ->
          {:walked, acc}

        {:stopped, acc} ->
          {:stopped, acc}

        {:page_done, acc} ->
          Process.sleep(Keyword.get(opts, :pause_ms, @pause_ms))
          walk(acc, spec, fun, opts)
      end
    else
      {:stopped, acc}
    end
  end

  defp step(row, :end, acc, spec, fun, opts),
    do: step(row, {:page_done, acc}, acc, spec, fun, opts)

  defp step({user, vault, id}, {:page_done, acc}, _start, spec, fun, opts) do
    case outcome(spec, fun, user, vault, id) do
      :stopped ->
        {:halt, {:stopped, acc}}

      outcome ->
        acc = tally(acc, spec, id, outcome)
        if NoteScan.go_on?(opts), do: {:cont, {:page_done, acc}}, else: {:halt, {:stopped, acc}}
    end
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

  defp outcome(spec, fun, user, vault, id) do
    case NoteScan.safe(fn -> fun.(user, vault, id) end) do
      {:error, reason} -> if NoteScan.gone?(id), do: :gone, else: {spec.failed, label(reason)}
      outcome -> outcome
    end
  end

  # Never a term that could carry more than a name.
  defp label(reason) when is_atom(reason), do: reason
  defp label(_reason), do: :error

  defp tally(acc, spec, id, outcome) do
    {count, why} = if is_tuple(outcome), do: outcome, else: {outcome, nil}
    key = to_string(count)

    if count == spec.failed and acc[key] < @max_logged, do: warn(spec, id, why)

    acc = acc |> Map.put("last_id", id) |> bump("met") |> bump(key)

    if why,
      do: Map.update!(acc, to_string(spec.whys[count]), &bump(&1, to_string(why))),
      else: acc
  end

  defp bump(map, key), do: Map.update(map, key, 1, &(&1 + 1))

  defp warn(spec, id, why) do
    Logger.warning(
      "#{spec.label} #{spec.failed_line}",
      Metadata.with_category(:warning, :data, note_hmac: HMAC.hash_id(id), reason: why)
    )
  end
end
