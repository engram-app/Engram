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

  # The save cuts only stored lines: one that cuts a waiting line looks like one
  # that never saw it.
  defp edit({:cut, at}, lines, name) do
    case if(name =~ "own", do: Enum.filter(lines, &(&1 =~ "stored")), else: lines) do
      [] -> lines
      cuttable -> List.delete(lines, Enum.at(cuttable, rem(at, length(cuttable))))
    end
  end

  defp edit_all(edits, lines, name) do
    edits
    |> Enum.with_index()
    |> Enum.scan(lines, fn {edit, i}, lines -> edit(edit, lines, "#{name}#{i}") end)
  end

  property "the save is exact, and an edit it never saw stays once" do
    check all(
            seen <- edits(6),
            unseen <- list_of(integer(0..40), max_length: 3),
            own <- edits(4),
            max_runs: 300
          ) do
      old = for i <- 1..5, do: "stored#{i} line\n"
      seen = edit_all(seen, old, "seen")
      served = List.last(seen) || old
      unseen = unseen |> Enum.map(&{:add, &1}) |> edit_all(served, "unseen")
      sent = Enum.join(own |> edit_all(served, "own") |> List.last() || served)

      state = state(Enum.join(old))
      updates = log(state, Enum.map(seen ++ unseen, &Enum.join/1))
      merged = merge(state, updates, sent)

      added = for {_, i} <- Enum.with_index(unseen), do: "unseen#{i} line 😀\n"
      for line <- added, do: assert(length(String.split(merged, line)) == 2)
      assert String.replace(merged, added, "") == sent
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
  end

  test "a big note with many changes is quick" do
    line = &"line #{&1} of a note with a [[link]] in it\n"
    old = Enum.map_join(1..20_000, line)
    new = String.replace(old, ~r/(line \d*00 .*)\[\[link/, "\\1[[folder/link")
    sent = "top\n" <> new <> "end\n"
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
