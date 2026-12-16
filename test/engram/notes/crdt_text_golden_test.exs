defmodule Engram.Notes.CrdtTextGoldenTest do
  @moduledoc """
  Golden tests for the B0 gate of "store the note body once": the text
  `CrdtText.derive/3` reads off a stored state (plus tail) is byte for byte
  the text the write stored (`merge_plaintext`'s `text`, what `content_ct`
  holds) and what today's Yex projection (`CrdtBridge.project/2`) returns.
  A byte of drift moves `content_hash` (a paid re-embed) or serves a user a
  body they did not write, so every case asserts both.

  Corpus: the 809 chunker golden notes (seeded, then edited three times
  each so their states carry tombstones and a second client), plus unicode,
  empty, frontmatter (good, degraded, non-string), large, tombstone-heavy,
  tail-replay and canvas cases.
  """
  use ExUnit.Case, async: true

  alias Engram.Notes.{CanvasCodec, CrdtBridge, CrdtText}
  alias Engram.Test.GoldenFixture

  @md "Golden.md"

  # Seed `text` as the write path does for markdown, then return the stored
  # state and the stored text.
  defp seed(text, state \\ nil) do
    {:ok, %{state: state, text: stored}} =
      CrdtBridge.merge_plaintext(state, text, CrdtBridge.merge_opts(@md))

    {state, stored}
  end

  # Today's replay: a row that will not apply is skipped
  # (`CrdtPersistence.apply_tail_rows/4`).
  defp yex_text(state, tail, path) do
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    Enum.each(tail, &Yex.apply_update(doc, &1))
    CrdtBridge.project(doc, path)
  end

  defp assert_golden(state, tail \\ [], stored, path \\ @md) do
    kind = CrdtText.kind(path)
    assert {:ok, derived, _clients} = CrdtText.derive(state, tail, kind)
    # Never print note text on failure: report sizes and the first diff offset.
    same? = derived == stored and derived == yex_text(state, tail, path)

    assert same?,
           "derive drifted: #{byte_size(derived)} bytes vs stored #{byte_size(stored)}, " <>
             "first diff at #{first_diff(derived, stored)}"
  end

  defp first_diff(a, b) do
    Enum.zip(:binary.bin_to_list(a), :binary.bin_to_list(b))
    |> Enum.find_index(fn {x, y} -> x != y end) || min(byte_size(a), byte_size(b))
  end

  # A deterministic edit: drop a slice and insert a marker, on grapheme
  # boundaries so the text stays valid UTF-8.
  defp edit(text, round) do
    g = String.graphemes(text)
    n = length(g)
    at = rem(round * 7919, max(n, 1))
    cut = min(rem(round * 31, 13), n - at)
    {left, rest} = Enum.split(g, at)
    Enum.join(left) <> "[edit #{round} ✓]" <> Enum.join(Enum.drop(rest, cut))
  end

  # The state after a client on a second id makes `next` from `state`, as
  # an update (a tail row) and as the merged state.
  defp client_update(state, next) do
    {:ok, client} = CrdtBridge.doc_from_state(state)
    sv = Yex.encode_state_vector!(client)
    CrdtBridge.ingest_plaintext(client, next, CrdtBridge.merge_opts(@md))
    {:ok, update} = Yex.encode_state_as_update(client, sv)
    update
  end

  # Module level: ExUnit refuses `setup_all` inside a describe (the file
  # would not compile and no test in it would run).
  setup_all do
    %{notes: GoldenFixture.chunker_inputs()}
  end

  describe "809 golden notes" do
    test "seeded state derives the stored text", %{notes: notes} do
      assert length(notes) == 809

      for note <- notes do
        {state, stored} = seed(note)
        assert_golden(state, stored)
      end
    end

    test "after three edits (tombstones, second client) the state still derives it",
         %{notes: notes} do
      for note <- notes do
        {state, _} = seed(note)

        Enum.reduce(1..3, state, fn round, state ->
          {state, stored} = seed(edit(note, round), state)
          assert_golden(state, stored)
          state
        end)
      end
    end
  end

  describe "edge cases" do
    test "empty note and frontmatter-only note" do
      for text <- ["", "---\ntitle: Only\n---\n", "\n", "---\n---\n"] do
        {state, stored} = seed(text)
        assert_golden(state, stored)
      end
    end

    test "no state at all is the empty text" do
      assert {:ok, "", 0} = CrdtText.derive(nil, [], :text)
    end

    test "unicode: CJK, RTL, combining marks, emoji ZWJ, astral, BOM, NUL" do
      for text <- [
            "日本語のノート\n中文笔记\n한국어 메모\n",
            "مرحبا بالعالم\nשלום עולם\n",
            "é å ö Bengali ো\n",
            "👩‍👩‍👧‍👦 🇺🇸 🏳️‍🌈 𝕳𝖊𝖑𝖑𝖔 \u{10FFFD}\n",
            "﻿bom first\n",
            "nul \u0000 inside\n",
            "---\ntitle: \"Ünïcödé 日本\"\ntags: [α, β]\n---\n# Ünïcödé\n"
          ] do
        {state, stored} = seed(text)
        assert_golden(state, stored)
      end
    end

    test "frontmatter: good keys, degraded keys (raw spans), duplicates" do
      for text <- [
            "---\ntitle: Hello\ntags:\n  - a\n  - b\ncount: 3\n---\nbody\n",
            "---\ntitle: Hello\nbad: [unclosed\n---\nbody\n",
            "---\nnested:\n  a: 1\n  b: [x, y]\ndate: 2026-12-16\n---\n\nbody\n"
          ] do
        {state, stored} = seed(text)
        assert_golden(state, stored)
        {state, stored} = seed(String.replace(text, "body", "body edited"), state)
        assert_golden(state, stored)
      end
    end

    test "a non-string frontmatter value takes the Yex fallback and still matches" do
      {state, _} = seed("---\ntitle: x\n---\nbody\n")
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      Yex.Map.set(Yex.Doc.get_map(doc, "frontmatter"), "title", 42)
      {:ok, state} = Yex.encode_state_as_update(doc)
      assert_golden(state, CrdtBridge.project_doc(doc))
    end

    test "large note (2 MB)" do
      text = String.duplicate("Line of prose with ünïcödé and 日本語. ", 50_000)
      {state, stored} = seed(text)
      assert_golden(state, stored)
      {state, stored} = seed(edit(text, 5), state)
      assert_golden(state, stored)
    end

    test "tombstone-heavy note (200 edit rounds)" do
      base = String.duplicate("abcdefghij klmnopqrst\n", 400)

      {state, stored} =
        Enum.reduce(1..200, seed(base), fn round, {state, _} ->
          seed(edit(base, round), state)
        end)

      assert_golden(state, stored)
    end

    test "tail rows replay after the state, and a state-less tail (genesis)" do
      {state, _} = seed("base body\n")
      u1 = client_update(state, "base body\nfrom the tail\n")
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      :ok = Yex.apply_update(doc, u1)
      {:ok, mid} = Yex.encode_state_as_update(doc)
      u2 = client_update(mid, "---\ntitle: T\n---\nbase body\nfrom the tail\nagain\n")

      assert_golden(state, [u1, u2], yex_text(state, [u1, u2], @md))
      assert {:ok, text, _} = CrdtText.derive(state, [u1, u2], :text)
      assert text == "---\ntitle: T\n---\nbase body\nfrom the tail\nagain\n"

      {full, stored} = seed("genesis body lives in the tail\n")
      assert_golden(nil, [full], stored)
    end

    test "canvas projects through the codec" do
      json =
        ~s({"nodes":[{"id":"a","type":"text","text":"日本 ✓","x":0,"y":0,"width":250,"height":60}],"edges":[]})

      doc = CrdtBridge.new_doc()
      :ok = CanvasCodec.seed_into(doc, json)
      {:ok, state} = Yex.encode_state_as_update(doc)
      assert_golden(state, [], CanvasCodec.project(doc), "Board.canvas")
    end

    test "non-projectable paths have no derive kind" do
      assert CrdtText.kind("data.txt") == nil
      assert CrdtText.kind("a.md") == :text
      assert CrdtText.kind("b.canvas") == :canvas
    end

    test "bytes that fail the bounds walk are refused before any decoder" do
      assert {:error, :unsafe} = CrdtText.derive(<<0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>, [], :text)
    end

    # Today's read (`CrdtPersistence.apply_tail_rows/4`) skips a tail row that
    # will not apply and keeps the rest; the derive must serve the same text,
    # not refuse the note.
    test "a bad tail row is skipped and the later rows still apply, as today's replay" do
      {state, _} = seed("ok\n")
      good = client_update(state, "ok\nand more\n")

      assert_golden(state, [<<1>>, good], "ok\nand more\n")
      # Crafted counts never reach Yex here (y_ex would size a buffer off them).
      assert {:ok, "ok\nand more\n", _} =
               CrdtText.derive(state, [<<0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>, good], :text)

      # The Yex fallback (a non-string frontmatter value) skips it too.
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      Yex.Array.push(Yex.Doc.get_array(doc, "frontmatter_order"), "n")
      Yex.Map.set(Yex.Doc.get_map(doc, "frontmatter"), "n", 42)
      {:ok, odd} = Yex.encode_state_as_update(doc)
      {:ok, doc} = CrdtBridge.doc_from_state(odd)
      :ok = Yex.apply_update(doc, good)
      assert {:ok, text, _} = CrdtText.derive(odd, [<<1>>, good], :text)
      assert text == CrdtBridge.project_doc(doc)
    end
  end
end
