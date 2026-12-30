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

  Bodies are compared with LF line ends, as the merge compares them. Only the
  newest rows are tried (`@tries`), so the work is bounded; a save that missed
  more of them than that counts as holding none. The byte loops are native
  (`Engram.Native.utf8_offsets/2`) or `:binary` BIFs: the body is never
  converted.
  """

  alias Engram.Native
  alias Engram.Notes.LineEndings

  # How many rows are tried, newest first: each reads the whole note, and the
  # save holds a database connection meanwhile.
  @tries 8

  # Bytes compared at a time.
  @block 65_536

  @type change :: %{
          at: non_neg_integer(),
          was_at: non_neg_integer(),
          ins: binary(),
          del: binary()
        }

  @doc """
  How many of the log's rows the saved `body` holds, on top of the `stored`
  body. `deltas`: what each row did to the body (`CrdtBridge.body_delta/2`),
  oldest first.
  """
  @spec count(String.t(), [Yex.Text.delta()], String.t()) :: non_neg_integer()
  def count(stored, deltas, body) do
    body = LineEndings.to_lf(body)
    total = length(deltas)

    [{:keep, 0, units(stored)}]
    |> newest_rows(deltas)
    |> Enum.find_value(0, fn {n, pieces} -> seen?(pieces, stored, body, n == total) && n end)
  end

  # `{n, what rows 1..n did to the stored body}` for the newest rows, newest
  # first. A delta that does not fit ends it there.
  defp newest_rows(pieces, deltas) do
    {_, rows} =
      Enum.reduce_while(deltas, {pieces, [{0, pieces}]}, fn delta,
                                                            {pieces, [{n, _} | _] = rows} ->
        case follow(pieces, delta, []) do
          {:ok, pieces} -> {:cont, {pieces, Enum.take([{n + 1, pieces} | rows], @tries)}}
          _ -> {:halt, {pieces, rows}}
        end
      end)

    Enum.reject(rows, &match?({0, _}, &1))
  end

  # The body as pieces, in UTF-16 units: `{:keep | :del, at, units}` of the
  # stored one and `{:ins, text, units}`. `follow/3` makes the next row's delta
  # part of them.
  defp follow(pieces, [], acc), do: {:ok, Enum.reverse(acc, pieces)}
  defp follow([{:del, _, _} = gone | rest], delta, acc), do: follow(rest, delta, [gone | acc])

  # Typed rows grow one piece, or a long log would make a long list.
  defp follow(pieces, [%{insert: text} | delta], [{:ins, typed, size} | acc])
       when is_binary(text),
       do: follow(pieces, delta, [{:ins, typed <> text, size + units(text)} | acc])

  defp follow(pieces, [%{insert: text} | delta], acc) when is_binary(text),
    do: follow(pieces, delta, [{:ins, text, units(text)} | acc])

  defp follow([{_, _, size} = piece | rest], [op | delta], acc) do
    case op do
      %{retain: n} when n >= size -> follow(rest, less(op, n - size, delta), [piece | acc])
      %{delete: n} when n >= size -> follow(rest, less(op, n - size, delta), gone(piece, acc))
      %{retain: n} -> with {a, b} <- cut(piece, n), do: follow([b | rest], delta, [a | acc])
      %{delete: n} -> with {a, b} <- cut(piece, n), do: follow([b | rest], delta, gone(a, acc))
      _ -> :error
    end
  end

  defp follow([], _delta, _acc), do: :error

  defp less(_op, 0, delta), do: delta
  defp less(%{retain: _}, n, delta), do: [%{retain: n} | delta]
  defp less(%{delete: _}, n, delta), do: [%{delete: n} | delta]

  defp gone({:keep, at, size}, acc), do: [{:del, at, size} | acc]
  defp gone({:ins, _, _}, acc), do: acc

  defp cut({:keep, at, size}, n), do: {{:keep, at, n}, {:keep, at + n, size - n}}

  defp cut({:ins, text, size}, n) do
    with [at] <- Native.utf8_offsets(text, [n]),
         do: {{:ins, head(text, at), n}, {:ins, drop(text, at), size - n}}
  end

  defp units(text), do: text |> Native.utf16_offsets([byte_size(text)]) |> hd()

  defp seen?(pieces, stored, body, all?) do
    ends = for {kind, at, size} <- pieces, kind != :ins, do: at + size

    case Native.utf8_offsets(stored, ends) do
      nil ->
        false

      ends ->
        {[], _, {before, now, changes}} =
          Enum.reduce(pieces, {ends, 0, {"", "", []}}, fn
            {:ins, text, _}, {ends, from, acc} ->
              {ends, from, place({:ins, LineEndings.to_lf(text)}, acc)}

            {kind, _, _}, {[until | ends], from, acc} ->
              text = stored |> binary_part(from, until - from) |> LineEndings.to_lf()
              {ends, until, place({kind, text}, acc)}
          end)

        body == now or in_common?(Enum.reverse(changes), before, now, body, all?)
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
    start = common_prefix(now, body)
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
    common = common_suffix(now, body)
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
    head = common_prefix(ins, del)
    ins = drop(ins, head)
    del = drop(del, head)
    tail = common_suffix(ins, del)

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
  # Looked at for one block each way, so many changes in one long run of a
  # letter stay cheap; a run that goes on is taken as endless (not seen).
  defp slide(text, at, size) do
    left = min(at, @block)
    right = min(byte_size(text) - at - size, @block)
    before = &binary_part(text, &1 - left, left)
    behind = &binary_part(text, &1, right)

    {reach(common_suffix(before.(at), before.(at + size)), byte_size(text)),
     reach(common_prefix(behind.(at), behind.(at + size)), byte_size(text))}
  end

  # A character is at most 4 bytes, so a full block may count 3 short.
  defp reach(same, endless), do: if(same > @block - 4, do: endless, else: same)

  # Both in bytes, but whole characters only: the letters of one script start
  # with the same byte, so two that differ would agree in half a letter.
  defp common_prefix(a, b), do: whole_head(a, same_head(a, b, 0))
  defp common_suffix(a, b), do: whole_tail(a, same_tail(a, b, 0))

  defp whole_head(text, n) when n > 0 and n < byte_size(text),
    do: if(inside_char?(text, n), do: whole_head(text, n - 1), else: n)

  defp whole_head(_text, n), do: n

  defp whole_tail(text, n) when n > 0,
    do: if(inside_char?(text, byte_size(text) - n), do: whole_tail(text, n - 1), else: n)

  defp whole_tail(_text, n), do: n

  defp inside_char?(text, at), do: Bitwise.band(:binary.at(text, at), 0xC0) == 0x80

  # Equal blocks are skipped whole, far faster than the BIF on a long text.
  defp same_head(a, b, n) do
    case {a, b} do
      {<<_::binary-size(^n), block::binary-size(@block), _::binary>>,
       <<_::binary-size(^n), block::binary-size(@block), _::binary>>} ->
        same_head(a, b, n + @block)

      _ ->
        n + :binary.longest_common_prefix([drop(a, n), drop(b, n)])
    end
  end

  defp same_tail(a, b, n) do
    {a_at, b_at} = {byte_size(a) - n - @block, byte_size(b) - n - @block}

    if min(a_at, b_at) >= 0 and binary_part(a, a_at, @block) == binary_part(b, b_at, @block),
      do: same_tail(a, b, n + @block),
      else: n + :binary.longest_common_suffix([head(a, a_at + @block), head(b, b_at + @block)])
  end

  defp head(text, size), do: binary_part(text, 0, size)
  defp drop(text, size), do: binary_part(text, size, byte_size(text) - size)
end
