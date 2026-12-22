defmodule Engram.Links.LinkAge do
  @moduledoc """
  When each link was first written: `note_links.inserted_at` (#3155).

  The row holds the time of the note write that first carried the link, not
  the time the row was inserted. Rows are deleted and re-inserted whenever a
  note's links change, so `carry/4` hands the old times on. A rename job
  changes only links older than its rename (`older_only/3`); anything newer
  stays as typed.

  A spelling is the `target_key_hmac` of a link's target (case-blind, path
  included). Both functions are pure.
  """

  @type spelling :: binary()

  @doc """
  The time for each new link, in the order of `spellings`.

  `stored` is `{spelling, time}` of the rows being replaced. `respelled` is
  `{old, new}` for each link a rename rewrite changed, which keeps its time.
  A link with no stored copy gets `written_at.()`, called at most once. With
  fewer copies than before, the newest times are kept (the safe side).
  """
  @spec carry(
          [spelling()],
          [{spelling(), DateTime.t()}],
          [{spelling(), spelling()}],
          (-> DateTime.t())
        ) :: [DateTime.t()]
  def carry(spellings, stored, respelled, written_at) do
    pool =
      stored
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {spelling, times} -> {spelling, Enum.sort(times, DateTime)} end)
      |> respell(respelled)

    counts = Enum.frequencies(spellings)
    pool = Map.new(pool, fn {s, times} -> {s, Enum.take(times, -Map.get(counts, s, 0))} end)

    {times, _} =
      Enum.map_reduce(spellings, {pool, nil}, fn spelling, {pool, now} ->
        case pool do
          %{^spelling => [time | rest]} ->
            {time, {Map.put(pool, spelling, rest), now}}

          _ ->
            now = now || written_at.()
            {now, {pool, now}}
        end
      end)

    times
  end

  defp respell(pool, respelled) do
    Enum.reduce(respelled, pool, fn {old, new}, pool ->
      case pool do
        %{^old => [time | rest]} when old != new ->
          pool
          |> Map.put(old, rest)
          |> Map.update(new, [time], &Enum.sort([time | &1], DateTime))

        _ ->
          pool
      end
    end)
  end

  @doc """
  The `occurrences` a rename may change. `older` counts the note's links first
  written before the rename, per spelling; the `nil` entry (rows with no
  current key) counts toward any spelling. A spelling with more copies in the
  text than older rows is left whole: which copy is new is unknown.
  """
  @spec older_only([map()], %{(spelling() | nil) => non_neg_integer()}, (map() -> spelling())) ::
          [map()]
  def older_only(occurrences, older, spelling_of) do
    unkeyed = Map.get(older, nil, 0)

    occurrences
    |> Enum.group_by(spelling_of)
    |> Enum.flat_map(fn {spelling, copies} ->
      if length(copies) <= Map.get(older, spelling, 0) + unkeyed, do: copies, else: []
    end)
  end
end
