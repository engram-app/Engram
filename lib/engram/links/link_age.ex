defmodule Engram.Links.LinkAge do
  @moduledoc """
  When each link was first written: `note_links.inserted_at` (#3155).

  The row holds the time of the note write that first carried the link, not
  the time the row was inserted. Rows are deleted and re-inserted whenever a
  note's links change, so `carry/4` hands the old times on. A rename job
  changes only links older than its rename (`older_only/3`); anything newer
  stays as typed.

  A spelling is the place of a link (a property or not) with the
  `target_key_hmac` of its target (case-blind, path included). A property and
  the body never share an age or a count: notes last read before properties
  counted have rows for the body alone. Both functions are pure.
  """

  @typedoc "`{property?, target_key_hmac}`"
  @type spelling :: {boolean(), binary()}

  @doc """
  The time for each new link, in the order of `spellings`.

  `stored` is `{spelling, time}` of the rows being replaced. `respelled` is
  `{old, new, left_at}` for each link a rename rewrite changed. It keeps its
  time, or takes `left_at` (may be nil) if that is newer: when another row left
  the new name, so that row's rename does not take the link for its own (#3456).
  A link with no stored copy gets `written_at.()`, called at most once. With
  fewer copies than before, the newest times are kept (the safe side).
  """
  @spec carry(
          [spelling()],
          [{spelling(), DateTime.t()}],
          [{spelling(), spelling(), DateTime.t() | nil}],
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

  # All times leave their old spelling before any joins a new one: one write may
  # respell `a` to `b` and `b` to `a`.
  defp respell(pool, respelled) do
    {moved, pool} =
      Enum.flat_map_reduce(respelled, pool, fn {old, new, left_at}, pool ->
        case pool do
          %{^old => [time | rest]} when old != new ->
            {[{new, newest(time, left_at)}], Map.put(pool, old, rest)}

          _ ->
            {[], pool}
        end
      end)

    Enum.reduce(moved, pool, fn {new, time}, pool ->
      Map.update(pool, new, [time], &Enum.sort([time | &1], DateTime))
    end)
  end

  defp newest(time, nil), do: time
  defp newest(time, left_at), do: Enum.max([time, left_at], DateTime)

  @doc """
  The `occurrences` a rename may change. `older` counts the note's links first
  written before the rename, per spelling; a `nil` key (rows with no
  current key) counts toward any spelling of its place. A spelling with more copies in the
  text than older rows is left whole: which copy is new is unknown.
  """
  @spec older_only([map()], %{{boolean(), binary() | nil} => non_neg_integer()}, (map() ->
                                                                                    spelling())) ::
          [map()]
  def older_only(occurrences, older, spelling_of) do
    occurrences
    |> Enum.group_by(spelling_of)
    |> Enum.flat_map(fn {{property?, _key} = spelling, copies} ->
      rows = Map.get(older, spelling, 0) + Map.get(older, {property?, nil}, 0)
      if length(copies) <= rows, do: copies, else: []
    end)
  end
end
