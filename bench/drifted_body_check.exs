# What `Engram.Notes.DriftedBody.check/4` adds to a save: one derive of the
# row's CRDT state and one HMAC (a room's first checkpoint), or one projection
# and one HMAC (a REST or MCP write, whose merge has the doc). Run: MIX_ENV=test mix run --no-start bench/drifted_body_check.exs
alias Engram.Notes.{CrdtBridge, CrdtText}

line = "Some words of a note, with a [[link]] and a #tag in them.\n"
key = :crypto.strong_rand_bytes(32)

median = fn fun ->
  times = for _ <- 1..15, do: elem(:timer.tc(fun), 0)
  times |> Enum.sort() |> Enum.at(7)
end

for {name, bytes} <- [{"4 KB", 4_096}, {"64 KB", 65_536}, {"10 MB", 10 * 1024 * 1024}] do
  text = "---\na: 1\n---\n" <> String.duplicate(line, div(bytes, byte_size(line)))
  {:ok, %{state: state}} = CrdtBridge.merge_plaintext(nil, text)

  # The part of today's save that grows with the note: load, project, encode.
  save = fn ->
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    :ok = Yex.apply_update(doc, state)
    projected = CrdtBridge.project(doc, "a.md")
    {:ok, _} = Yex.encode_state_as_update(doc)
    Engram.Crypto.hmac_content_hash(key, projected)
  end

  check = fn ->
    {:ok, shown, _} = CrdtText.derive(state, [], :text)
    Engram.Crypto.hmac_content_hash(key, shown)
  end

  {:ok, doc} = CrdtBridge.doc_from_state(state)
  hash_only = fn -> Engram.Crypto.hmac_content_hash(key, CrdtBridge.project(doc, "a.md")) end

  IO.puts(
    "BENCH #{name}: save #{median.(save)} us, a room's check adds #{median.(check)} us, " <>
      "a REST or MCP write's #{median.(hash_only)} us"
  )
end
