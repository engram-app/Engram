defmodule Engram.Notes.SeenEdits do
  @moduledoc """
  Which edits waiting in a note's update log a whole-note save already holds
  (#3478).

  A save without a `base_hash` does not say which text its writer had. Reads
  serve the stored snapshot plus the log, so the writer had the text of the log
  up to some row. `count/3` finds a row whose text the saved body still agrees
  with at every change made so far. The save is then a change FROM that text:
  taken as a change from the snapshot, the waiting edits it holds go in twice.

  The one rule: the body is that row's text, or each change lies whole in the
  start or the end the two have in common. So a save that edits one region is
  recognised, and one that edits both sides of a waiting edit is not (0 = the
  snapshot): that edit then goes in beside the save's own copy. Only a
  `base_hash` settles that.

  What holds for every save:
    * Waiting text the save does not hold is never deleted. A row counts only
      when the body holds all text added up to it, and later rows merge beside
      the save.
    * A save counted as holding every row lands exactly as sent.

  Bodies are compared with LF line ends, as the merge compares them. The scans
  are `:binary` BIFs, so there is no byte loop to move to the native code.
  """

  alias Engram.Notes.{CrdtBridge, LineEndings}

  # The newest rows are tried one at a time, for a writer who missed only the
  # last few; the older ones are searched by halves.
  @one_by_one 8

  @type change :: %{
          at: non_neg_integer(),
          was_at: non_neg_integer(),
          ins: binary(),
          del: binary()
        }

  @doc """
  How many of `updates` (the log's, oldest first) the saved `body` holds, on
  top of the snapshot `state`.
  """
  @spec count(binary(), [binary()], String.t()) :: non_neg_integer()
  def count(state, updates, body) do
    body = LineEndings.to_lf(body)
    total = length(updates)
    seen? = fn n -> seen?(state, Enum.take(updates, n), body, n == total) end
    oldest = max(total - @one_by_one, 0)

    Enum.find(total..oldest//-1, seen?) || search(seen?, 0, oldest)
  end

  # `low` is seen, `high` is not. A later row can undo an earlier one, so this
  # may stop at an older row than the newest seen one. It never picks an unseen.
  defp search(_seen?, low, high) when high - low <= 1, do: low

  defp search(seen?, low, high) do
    mid = div(low + high, 2)
    if seen?.(mid), do: search(seen?, mid, high), else: search(seen?, low, mid)
  end

  defp seen?(state, updates, body, all?) do
    case changes(state, updates) do
      {:ok, before, now, changes} ->
        body == now or in_common?(changes, before, now, body, all?)

      :error ->
        false
    end
  end

  # The body before and after `updates`, and what they changed in it.
  defp changes(state, updates) do
    with {:ok, doc} <- CrdtBridge.doc_from_state(state),
         before = CrdtBridge.body_of(doc),
         {:ok, delta} <- CrdtBridge.body_delta(doc, updates),
         {:ok, pieces} <- pieces(delta, utf16(before), []) do
      {before, now, changes} = Enum.reduce(pieces, {"", "", []}, &place/2)
      {:ok, before, now, Enum.reverse(changes)}
    else
      _ -> :error
    end
  end

  # The delta counts in UTF-16 units: cut the old body there, back to UTF-8.
  defp pieces([], rest, acc), do: keep(rest, acc, &{:ok, Enum.reverse(&1)})

  defp pieces([%{insert: text} | delta], rest, acc) when is_binary(text),
    do: pieces(delta, rest, [{:ins, LineEndings.to_lf(text)} | acc])

  defp pieces([%{retain: n} | delta], rest, acc) when byte_size(rest) >= n * 2 do
    <<kept::binary-size(^n * 2), rest::binary>> = rest
    keep(kept, acc, &pieces(delta, rest, &1))
  end

  defp pieces([%{delete: n} | delta], rest, acc) when byte_size(rest) >= n * 2 do
    <<gone::binary-size(^n * 2), rest::binary>> = rest
    with {:ok, text} <- utf8(gone), do: pieces(delta, rest, [{:del, text} | acc])
  end

  defp pieces(_delta, _rest, _acc), do: :error

  defp keep(utf16, acc, next),
    do: with({:ok, text} <- utf8(utf16), do: next.([{:keep, text} | acc]))

  defp utf16(text), do: :unicode.characters_to_binary(text, :utf8, {:utf16, :little})

  defp utf8(utf16) do
    case :unicode.characters_to_binary(utf16, {:utf16, :little}, :utf8) do
      text when is_binary(text) -> {:ok, LineEndings.to_lf(text)}
      _ -> :error
    end
  end

  # Touching inserts and deletes are one change.
  defp place({:keep, ""}, acc), do: acc
  defp place({:keep, text}, {before, now, changes}), do: {before <> text, now <> text, changes}

  defp place({kind, text}, {before, now, changes}) do
    {change, changes} =
      case changes do
        [%{at: at, ins: ins} = last | older] when at + byte_size(ins) == byte_size(now) ->
          {last, older}

        _ ->
          {%{at: byte_size(now), was_at: byte_size(before), ins: "", del: ""}, changes}
      end

    case kind do
      :ins -> {before, now <> text, [%{change | ins: change.ins <> text} | changes]}
      :del -> {before <> text, now, [%{change | del: change.del <> text} | changes]}
    end
  end

  # Each change is whole in the common start or, from some change on, the common
  # end. Those two may overlap in a shorter body, so the last change of the start
  # must also end in the body before the first one of the end begins.
  defp in_common?(changes, before, now, body, all?) do
    size = byte_size(now)
    start = :binary.longest_common_prefix([now, body])
    stop = size - common_end(now, body, start, all?)

    spans =
      for change <- changes, change = trim(change), change.ins != "" or change.del != "" do
        {left, right} = slack(change, before, now)
        margin = margin(change, all?)
        until = change.at + byte_size(change.ins)
        {change.at, until, change.at - left - margin >= stop, until + right + margin <= start}
      end

    {first, rest} = Enum.split_while(spans, &elem(&1, 3))
    Enum.all?(rest, &elem(&1, 2)) and in_order?(List.last(first), rest, byte_size(body) - size)
  end

  # With rows still to merge, the end is what the merge's own diff keeps: it
  # takes the start first (`CrdtBridge.diff_into_text/3`), and would delete the
  # rest.
  defp common_end(now, body, start, all?) do
    common = :binary.longest_common_suffix([now, body])
    if all?, do: common, else: min(common, min(byte_size(now), byte_size(body)) - start)
  end

  # A byte more must agree next to a deletion, which leaves no text to compare,
  # and next to any change when later rows may go on where it ends: else
  # "foo" would hold the first letter of a waiting "far", and split the word.
  defp margin(%{ins: ins}, true) when ins != "", do: 0
  defp margin(_change, _all?), do: 1

  defp in_order?({_, until, _, _}, [{at, _, _, _} | _], shift), do: until <= at + shift
  defp in_order?(_last, _rest, _shift), do: true

  # What the edit took out and put back is no change.
  defp trim(%{ins: ins, del: del} = change) do
    head = :binary.longest_common_prefix([ins, del])
    ins = drop(ins, head)
    del = drop(del, head)
    tail = :binary.longest_common_suffix([ins, del])

    %{
      at: change.at + head,
      was_at: change.was_at + head,
      ins: binary_part(ins, 0, byte_size(ins) - tail),
      del: binary_part(del, 0, byte_size(del) - tail)
    }
  end

  # A change among like text ("bb" to "bbb") could sit anywhere in it, so the
  # body must agree on all of that.
  defp slack(%{del: "", ins: ins, at: at}, _before, now), do: slide(now, at, byte_size(ins))

  defp slack(%{ins: "", del: del, was_at: at}, before, _now),
    do: slide(before, at, byte_size(del))

  defp slack(_replaced, _before, _now), do: {0, 0}

  # How far the run of `size` bytes at `at` can move and leave the same text.
  defp slide(text, at, size) do
    {:binary.longest_common_suffix([head(text, at), head(text, at + size)]),
     :binary.longest_common_prefix([drop(text, at), drop(text, at + size)])}
  end

  defp head(text, size), do: binary_part(text, 0, size)
  defp drop(text, size), do: binary_part(text, size, byte_size(text) - size)
end
