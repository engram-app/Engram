defmodule Engram.Notes.SeenEdits do
  @moduledoc """
  Which edits waiting in a note's update log a whole-note save already holds
  (#3478).

  A save without a `base_hash` does not say which text its writer had. Reads
  serve the stored snapshot plus the log, so the writer had the text of the
  log up to some row. `count/3` finds the newest such row the saved body shows
  every change of. The save is then a change FROM that text: taken as a change
  from the snapshot, the waiting edits it holds go into the note twice.

  A row counts only when the saved body shows all changes up to it, so the
  merge never drops waiting text that the save does not hold: in doubt the
  answer is an older row (0 = the snapshot), and the edits after it stay in the
  note beside the save, as they always did.

  A change is seen when either
    * the saved body equals the row's text from the start of the note past the
      change, or from the change to the end of the note, or
    * the saved body shows it, by itself when it is long enough and else next
      to its own surroundings, and the snapshot's text does not (a repeated
      line is no sign).

  Bodies are compared with LF line ends, as the merge compares them. The scans
  are `:binary` BIFs, so there is no byte loop to move to the native code.
  """

  alias Engram.Notes.{CrdtBridge, LineEndings}

  # The newest rows are tried one at a time, for a writer who missed only the
  # last few; the older ones are searched by halves.
  @one_by_one 8

  # Bytes of text around a change that must match too. The short one is for an
  # edit in a line that the save also changed near by.
  @contexts [32, 8]

  # An added text this long (bytes) is known by itself, wherever it stands.
  @telling 8

  # How far from its place a change is looked for, in bytes: bounds the scan of
  # a big note with many changes.
  @reach 65_536

  @type change :: %{
          at: non_neg_integer(),
          was_at: non_neg_integer(),
          ins: binary(),
          del: binary(),
          kept: {non_neg_integer(), non_neg_integer()}
        }

  @doc """
  How many of `updates` (the log's, oldest first) the saved `body` holds, on
  top of the snapshot `state`.
  """
  @spec count(binary(), [binary()], String.t()) :: non_neg_integer()
  def count(state, updates, body) do
    body = LineEndings.to_lf(body)
    total = length(updates)
    seen? = fn n -> seen?(state, Enum.take(updates, n), body) end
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

  defp seen?(state, updates, body) do
    case changes(state, updates) do
      {:ok, before, now, changes} ->
        body == now or Enum.all?(changes, &change_seen?(&1, before, now, body))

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
      {:ok, before, now, with_kept(changes, byte_size(now), [])}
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
          {%{at: byte_size(now), was_at: byte_size(before), ins: "", del: "", kept: {0, 0}},
           changes}
      end

    case kind do
      :ins -> {before, now <> text, [%{change | ins: change.ins <> text} | changes]}
      :del -> {before <> text, now, [%{change | del: change.del <> text} | changes]}
    end
  end

  # How much text next to each change was left alone, on both sides. Takes the
  # changes last to first, gives them first to last.
  defp with_kept([], _until, done), do: done

  defp with_kept([change | older], until, done) do
    from =
      case older do
        [%{at: at, ins: ins} | _] -> at + byte_size(ins)
        [] -> 0
      end

    kept = {change.at - from, until - change.at - byte_size(change.ins)}
    with_kept(older, change.at, [%{change | kept: kept} | done])
  end

  defp change_seen?(change, before, now, body) do
    change = trim(change)

    (change.ins == "" and change.del == "") or in_place?(change, before, now, body) or
      change |> places(before, now) |> Enum.any?(&in_context?(&1, before, now, body))
  end

  # An added "tail\n" among other lines is logged as "ail\nt" when the next line
  # starts with a "t" too (a cut line the same way). The save may have changed
  # that next line, so the change is also looked for where it could be instead:
  # as far left and right as it goes, and at a line start.
  defp places(%{ins: ins, del: del} = change, _before, _now) when ins != "" and del != "",
    do: [change]

  defp places(change, before, now) do
    # Only over text that no other change touched: there both texts are the same.
    {left, right} = slack(change, before, now)
    left = min(left, elem(change.kept, 0))
    right = min(right, elem(change.kept, 1))
    {text, at} = if change.del == "", do: {now, change.at}, else: {before, change.was_at}

    line =
      case text |> binary_part(at - left, left + right) |> :binary.matches("\n") do
        [] -> []
        found -> [elem(List.last(found), 0) + 1 - left]
      end

    for by <- Enum.uniq([0, -left, right | line]) do
      %{
        change
        | at: change.at + by,
          was_at: change.was_at + by,
          ins: binary_part(now, change.at + by, byte_size(change.ins)),
          del: binary_part(before, change.was_at + by, byte_size(change.del))
      }
    end
  end

  # What the edit took out and put back is no change.
  defp trim(%{ins: ins, del: del} = change) do
    head = :binary.longest_common_prefix([ins, del])
    ins = drop(ins, head)
    del = drop(del, head)
    tail = :binary.longest_common_suffix([ins, del])

    {left, right} = change.kept

    %{
      kept: {left + head, right + tail},
      at: change.at + head,
      was_at: change.was_at + head,
      ins: binary_part(ins, 0, byte_size(ins) - tail),
      del: binary_part(del, 0, byte_size(del) - tail)
    }
  end

  # `body` equals `now` from one end past the change. A change among like text
  # ("bb" to "bbb") could sit anywhere in it, so all of that must be equal, and
  # one byte more.
  defp in_place?(change, before, now, body) do
    {left, right} = slack(change, before, now)
    from = max(change.at - left - 1, 0)
    until = min(change.at + byte_size(change.ins) + right + 1, byte_size(now))

    until <= :binary.longest_common_prefix([now, body]) or
      from >= byte_size(now) - :binary.longest_common_suffix([now, body])
  end

  defp slack(%{del: "", ins: ins, at: at}, _before, now), do: slide(now, at, byte_size(ins))

  defp slack(%{ins: "", del: del, was_at: at}, before, _now),
    do: slide(before, at, byte_size(del))

  defp slack(_replaced, _before, _now), do: {0, 0}

  # How far the run of `size` bytes at `at` can move and leave the same text.
  defp slide(text, at, size) do
    {:binary.longest_common_suffix([head(text, at), head(text, at + size)]),
     :binary.longest_common_prefix([drop(text, at), drop(text, at + size)])}
  end

  # A deletion is seen when the saved body shows its two sides joined, or shows
  # neither end of the deleted text where that was.
  defp in_context?(%{ins: "", del: del} = change, before, now, body) do
    size = Enum.min(@contexts)
    {left, right} = around(now, change, size)
    saved = near(body, change.at, byte_size(body) - byte_size(now))

    joined? =
      Enum.any?(@contexts, fn size ->
        {left, right} = around(now, change, size)

        left != "" and right != "" and shows?(saved, left <> right) and
          not shows?(old(before, change, body), left <> right)
      end)

    joined? or
      not (shows?(saved, left <> head(del, size)) or shows?(saved, last(del, size) <> right))
  end

  defp in_context?(%{ins: ins} = change, before, now, body) do
    saved = near(body, change.at, byte_size(body) - byte_size(now))
    old = old(before, change, body)

    (byte_size(ins) >= @telling and covers?(saved, ins) and not covers?(old, ins)) or
      Enum.any?(@contexts, fn size ->
        around = around(now, change, size)

        Enum.any?(saved, &holds?(&1, ins, around)) and
          not Enum.any?(old, &holds?(&1, ins, around))
      end)
  end

  defp around(now, %{at: at, ins: ins}, size),
    do: {last(head(now, at), size), head(drop(now, at + byte_size(ins)), size)}

  # The parts of `text` where the place `at` may be now: a save that changed the
  # text by `shift` bytes did so after it or before it. `{part, first?, last?}`:
  # whether the part reaches the start and the end of the text.
  defp near(text, at, shift, reach \\ @reach) do
    size = byte_size(text)

    [at, at + shift]
    |> Enum.map(&{clamp(&1 - reach, size), clamp(&1 + reach, size)})
    |> Enum.uniq()
    |> Enum.map(fn {from, to} -> {binary_part(text, from, to - from), from == 0, to == size} end)
  end

  # Wider than the saved body's, so a repeat found there is found here too.
  defp old(before, change, body),
    do: near(before, change.was_at, byte_size(body) - byte_size(before), 2 * @reach)

  defp clamp(at, size), do: at |> max(0) |> min(size)

  defp shows?(parts, wanted),
    do: Enum.any?(parts, fn {text, _, _} -> :binary.match(text, wanted) != :nomatch end)

  # All of `ins` is in one part, in order, in pieces of `@telling` bytes or more
  # (the last one may be shorter): a long addition the save changed in places.
  defp covers?(parts, ins), do: Enum.any?(parts, fn {text, _, _} -> in_pieces?(text, ins) end)

  defp in_pieces?(_text, ""), do: true

  defp in_pieces?(text, ins) do
    case :binary.match(text, head(ins, @telling)) do
      :nomatch ->
        false

      {at, _size} ->
        text = drop(text, at)
        size = :binary.longest_common_prefix([text, ins])
        in_pieces?(drop(text, size), drop(ins, size))
    end
  end

  # All of `ins` is in the part: after `left`, before `right`, or split between
  # them with something new in the middle.
  defp holds?({text, first?, last?}, ins, {left, right}) do
    size = byte_size(ins)
    starts = if left == "", do: if(first?, do: [0], else: []), else: ends_of(text, left)

    stops =
      if right == "", do: if(last?, do: [byte_size(text)], else: []), else: starts_of(text, right)

    {start, front} = best(starts, &:binary.longest_common_prefix([drop(text, &1), ins]))
    {stop, back} = best(stops, &:binary.longest_common_suffix([head(text, &1), ins]))

    front == size or back == size or
      (front + back >= size and start + front <= stop - back)
  end

  defp best(places, length_at),
    do: places |> Enum.map(&{&1, length_at.(&1)}) |> Enum.max_by(&elem(&1, 1), fn -> {0, 0} end)

  defp ends_of(text, left), do: for({at, size} <- :binary.matches(text, left), do: at + size)
  defp starts_of(text, right), do: for({at, _size} <- :binary.matches(text, right), do: at)

  defp head(text, size), do: binary_part(text, 0, min(size, byte_size(text)))
  defp drop(text, size), do: binary_part(text, size, byte_size(text) - size)

  defp last(text, size) do
    size = min(size, byte_size(text))
    binary_part(text, byte_size(text) - size, size)
  end
end
