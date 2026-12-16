defmodule Engram.Notes.CrdtTextBadRowTest do
  @moduledoc """
  Todd 12-16: the derive keeps a warning on a row it cannot decode. A
  refused state and every skipped tail row warn (note id as an HMAC digest
  only) and count `[:engram, :notes, :crdt_derive_bad_row]`, as
  `CrdtPersistence.apply_tail_rows/4` warns on a row it skips. Without it a
  corrupt row stops being visible once B2 serves the derive.
  """
  # Telemetry handlers and captured logs are global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Engram.Crypto.HMAC
  alias Engram.Notes.{CrdtBridge, CrdtText}

  @event [:engram, :notes, :crdt_derive_bad_row]
  @crafted <<0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>

  setup do
    me = self()
    id = "bad-row-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      @event,
      fn _event, measurements, meta, _ -> send(me, {:bad_row, measurements, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    %{note_id: Ecto.UUID.generate()}
  end

  defp seed(text) do
    {:ok, %{state: state}} =
      CrdtBridge.merge_plaintext(nil, text, CrdtBridge.merge_opts("Bad.md"))

    state
  end

  defp client_update(state, next) do
    {:ok, client} = CrdtBridge.doc_from_state(state)
    sv = Yex.encode_state_vector!(client)
    CrdtBridge.ingest_plaintext(client, next, CrdtBridge.merge_opts("Bad.md"))
    {:ok, update} = Yex.encode_state_as_update(client, sv)
    update
  end

  defp assert_hashed_only(log, note_id) do
    assert log =~ "crdt derive bad row"
    assert log =~ HMAC.hash_id(note_id)
    refute log =~ note_id
  end

  test "skipped tail rows warn and count, and the text is still served", %{note_id: id} do
    state = seed("ok\n")
    good = client_update(state, "ok\nand more\n")

    log =
      capture_log(fn ->
        assert {:ok, "ok\nand more\n", _} =
                 CrdtText.derive(state, [<<1>>, @crafted, good], :text, note_id: id)
      end)

    assert_hashed_only(log, id)
    refute log =~ "and more"
    assert_received {:bad_row, %{count: 2}, %{reason: :tail_skipped}}
  end

  test "the Yex fallback path counts its skipped rows too", %{note_id: id} do
    state = seed("ok\n")
    good = client_update(state, "ok\nand more\n")
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    Yex.Array.push(Yex.Doc.get_array(doc, "frontmatter_order"), "n")
    Yex.Map.set(Yex.Doc.get_map(doc, "frontmatter"), "n", 42)
    {:ok, odd} = Yex.encode_state_as_update(doc)

    log =
      capture_log(fn ->
        assert {:ok, _, _} = CrdtText.derive(odd, [<<1>>, good], :text, note_id: id)
      end)

    assert_hashed_only(log, id)
    assert_received {:bad_row, %{count: 1}, %{reason: :tail_skipped}}
  end

  test "a refused state warns and counts by reason", %{note_id: id} do
    log =
      capture_log(fn ->
        assert {:error, :unsafe} = CrdtText.derive(@crafted, [], :text, note_id: id)
      end)

    assert_hashed_only(log, id)
    assert_received {:bad_row, %{count: 1}, %{reason: :unsafe}}
  end

  test "clean rows are silent", %{note_id: id} do
    state = seed("ok\n")
    good = client_update(state, "ok\nfine\n")

    log =
      capture_log(fn ->
        assert {:ok, _, _} = CrdtText.derive(state, [good], :text, note_id: id)
      end)

    refute log =~ "crdt derive bad row"
    refute_received {:bad_row, _, _}
  end
end
