defmodule Engram.Notes.SeenEditsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Engram.Notes.{CrdtBridge, SeenEdits}

  defp state(text) do
    {:ok, %{state: state}} = CrdtBridge.merge_plaintext(nil, text)
    state
  end

  # The update that turns each body into the next one, as a device would log it.
  defp log(state, bodies) do
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    text = Yex.Doc.get_text(doc, CrdtBridge.text_name())

    for body <- bodies do
      before = Yex.encode_state_vector!(doc)
      :ok = CrdtBridge.diff_into_text(text, body)
      Yex.encode_state_as_update!(doc, before)
    end
  end

  # The rows of a device that types `word` at `at`, one character each.
  defp typed(state, at, word) do
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    text = Yex.Doc.get_text(doc, CrdtBridge.text_name())

    for {char, i} <- word |> String.graphemes() |> Enum.with_index() do
      before = Yex.encode_state_vector!(doc)
      :ok = Yex.Text.insert(text, at + i, char)
      Yex.encode_state_as_update!(doc, before)
    end
  end

  defp merge(state, updates, sent) do
    {:ok, snapshot} = CrdtBridge.doc_from_state(state)
    {:ok, tail} = CrdtBridge.doc_from_state(state)
    Enum.each(updates, &(:ok = Yex.apply_update(tail, &1)))
    seen = &Enum.take(updates, SeenEdits.count(state, updates, &1))

    {:ok, merged} =
      CrdtBridge.merge_plaintext_relative_to_snapshot(snapshot, tail, sent, seen: seen)

    merged.text
  end

  defp count(old, bodies, sent) do
    state = state(old)
    SeenEdits.count(state, log(state, bodies), sent)
  end

  # One edit of a body of whole lines: `{:add, at}` a new line, `{:cut, at}` one out.
  defp edits(max),
    do: list_of({member_of([:add, :add, :cut]), integer(0..40)}, max_length: max)

  defp edit({:add, at}, lines, name),
    do: List.insert_at(lines, rem(at, length(lines) + 1), "#{name} line 😀\n")

  defp edit({:cut, _at}, [], _name), do: []
  defp edit({:cut, at}, lines, _name), do: List.delete_at(lines, rem(at, length(lines)))

  defp edit_all(edits, lines, name) do
    edits
    |> Enum.with_index()
    |> Enum.scan(lines, fn {edit, i}, lines -> edit(edit, lines, name.(i)) end)
  end

  # No two waiting lines start alike, so each is logged as the whole line it is.
  defp seen_name(i), do: "#{i}seen"
  defp unseen_name(i), do: <<?a + i>> <> "unseen"

  defp stored, do: for(i <- 1..5, do: "stored#{i} line\n")

  # Whatever the save changed, in however many places.
  property "waiting text the save does not hold is never deleted" do
    check all(
            seen <- edits(6),
            unseen <- list_of(integer(0..40), max_length: 3),
            own <- edits(4),
            max_runs: 500
          ) do
      seen = edit_all(seen, stored(), &seen_name/1)
      served = List.last(seen) || stored()
      unseen = unseen |> Enum.map(&{:add, &1}) |> edit_all(served, &unseen_name/1)
      sent = Enum.join(own |> edit_all(served, &"own#{&1}") |> List.last() || served)

      state = state(Enum.join(stored()))
      updates = log(state, Enum.map(seen ++ unseen, &Enum.join/1))
      merged = merge(state, updates, sent)

      # Not one waiting line is lost, seen or not, unless a later row cut it.
      waiting = Enum.filter(List.last(unseen) || served, &(&1 =~ "seen"))
      held_all? = SeenEdits.count(state, updates, sent) == length(updates)
      for line <- waiting, do: assert(merged =~ line)

      if held_all?, do: assert(merged == sent)
    end
  end

  # Waiting lines typed one character at a time, so a row can end mid-word.
  property "two devices' words at one place both stay whole" do
    check all(
            mine <- string([?f, ?o, ?a], min_length: 1, max_length: 6),
            other <- string([?f, ?o, ?a], min_length: 1, max_length: 6),
            {before, rest} <- member_of([{"one\n", ""}, {"one\n", "\ntwo\n"}, {"", "two"}]),
            max_runs: 500
          ) do
      other = other <> "-other"
      state = state(before <> rest)
      rows = typed(state, String.length(before), other)
      merged = merge(state, rows, before <> mine <> "-mine" <> rest)
      assert merged =~ other
    end
  end

  test "foo-mine beside a waiting far-other" do
    for {before, rest} <- [{"one\n", ""}, {"one\n", "\ntwo\n"}], by <- [1, 9] do
      rows = for n <- by..9//by, do: before <> String.slice("far-other", 0, n) <> rest
      state = state(before <> rest)
      merged = merge(state, log(state, rows), before <> "foo-mine" <> rest)
      assert merged =~ "far-other"
      assert merged =~ "foo-mine"
    end
  end

  # Not covered: a line put inside a waiting passage, or exactly where a waiting
  # row cut one.
  property "a line added beside waiting lines lands exactly as sent" do
    check all(
            adds <- list_of(integer(0..40), max_length: 6),
            at <- integer(0..40),
            max_runs: 500
          ) do
      seen = adds |> Enum.map(&{:add, &1}) |> edit_all(stored(), &seen_name/1)
      served = List.last(seen) || stored()
      {above, below} = Enum.split(served, rem(at, length(served) + 1))
      inside? = List.last(above, "") =~ "seen" and List.first(below, "") =~ "seen"

      if not inside? do
        sent = Enum.join(above ++ ["own line 😀\n"] ++ below)
        state = state(Enum.join(stored()))
        assert merge(state, log(state, Enum.map(seen, &Enum.join/1)), sent) == sent
      end
    end
  end

  # Text that repeats itself, where an unseen edit is easiest to take for seen.
  property "an edit the save never saw is kept among like text" do
    check all(
            old <- string([?a, ?b, ?\n], min_length: 1, max_length: 40),
            edit <- string([?a, ?b, ?\n], max_length: 12),
            at <- integer(0..40),
            cut <- integer(0..3),
            front? <- boolean(),
            max_runs: 500
          ) do
      {kept, rest} = String.split_at(old, at)
      waiting = kept <> edit <> String.slice(rest, cut..-1//1)
      sent = if front?, do: "c" <> old, else: old <> "c"

      state = state(old)
      merged = merge(state, log(state, [waiting]), sent)
      assert String.replace(merged, "c", "") == waiting
    end
  end

  test "the sent text is the newest row's, or an older one's" do
    bodies = ["a one\n", "a one two\n", "a one two three\n"]

    for {body, i} <- Enum.with_index(["a\n" | bodies]),
        do: assert(count("a\n", bodies, body) == i)
  end

  test "a change that is not in the body counts for nothing" do
    assert count("one\ntwo\n", ["one\ntwo\nthree\n"], "") == 0
    assert count("one\ntwo\n", ["one\ntwo\nthree\n"], "one\n") == 0
  end

  test "a row that left the body alone hides no edit" do
    assert count("one\n", ["one\n"], "other\n") == 1
  end

  # A repeated text can sit anywhere among its like.
  test "one more of the same is not taken for the edit" do
    assert count("abb", ["abbb"], "abbc") == 0
    assert count("aab", ["aaab"], "caab") == 0
    assert count("aab", ["ab"], "aabc") == 0
    assert count("ab", ["a"], "abc") == 0
  end

  test "a big note with many changes is quick" do
    line = &"line #{&1} of a note with a [[link]] in it\n"
    old = Enum.map_join(1..20_000, line)
    new = String.replace(old, ~r/(line \d*00 .*)\[\[link/, "\\1[[folder/link")
    sent = String.replace(new, "line 10050 of", "line 10050 out of")
    state = state(old)
    updates = log_each_link(state)

    {micros, 1} = :timer.tc(fn -> SeenEdits.count(state, updates, sent) end)
    assert micros < 5_000_000
  end

  # Many small changes in one update, as a link rewrite logs them.
  defp log_each_link(state) do
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    before = Yex.encode_state_vector!(doc)
    text = Yex.Doc.get_text(doc, CrdtBridge.text_name())

    ~r/line \d*00 .*\[\[(?=link)/
    |> Regex.scan(CrdtBridge.body_of(doc), return: :index)
    |> Enum.reverse()
    |> Enum.each(fn [{at, size}] -> Yex.Text.insert(text, at + size, "folder/") end)

    [Yex.encode_state_as_update!(doc, before)]
  end
end
