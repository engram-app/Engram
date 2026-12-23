defmodule Engram.Notes.DeleteBaseHeadTest do
  # The stale-delete check (Engram-obsidian#745) always rebuilds the doc, even
  # when `base_sv` hashes to the stored `crdt_head`: that column can lag the
  # log, and trusting it would accept a stale delete. Plus the head format.
  # async: false: the edits below run in :global rooms.
  use Engram.DataCase, async: false

  alias Engram.{Notes, QueryRecorder}
  alias Engram.Notes.{CrdtBridge, CrdtRegistry, CrdtTransport}

  @event [:engram, :crdt, :delete_base_check]

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "DeleteHead", Ecto.UUID.generate())

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "Notes/head.md", "content" => "seen"},
        actor: "api"
      )

    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)

    id = "delete-base-#{System.unique_integer([:positive])}"
    me = self()

    :telemetry.attach(
      id,
      @event,
      fn _, measurements, meta, _ -> send(me, {:checked, measurements, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    %{user: user, vault: vault, note: note}
  end

  describe "the stale-delete check" do
    test "a current base_sv deletes, through the full rebuild even when the stored head matches",
         %{user: user, vault: vault, note: note} do
      {_device, seen} = device_copy(user, vault, note.id)
      {:ok, head} = CrdtTransport.backfill_head(user, vault, note.id)
      assert {:ok, ^head} = CrdtTransport.vector_head(seen)

      {result, queries} =
        QueryRecorder.record(fn ->
          Notes.delete_note_by_id(user, vault, note.id, base_sv: seen)
        end)

      assert result == :ok
      refute Notes.note_in_vault?(user, vault.id, note.id)
      assert_received {:checked, %{duration: d}, %{outcome: :ok}} when is_integer(d) and d >= 0
      assert doc_reads(queries) != []
    end

    test "a stale base_sv is refused", %{user: user, vault: vault, note: note} do
      {_device, stale} = device_copy(user, vault, note.id)
      edit_elsewhere(user, vault, note.id, "seen, then edited elsewhere")
      {:ok, _} = CrdtTransport.backfill_head(user, vault, note.id)

      assert Notes.delete_note_by_id(user, vault, note.id, base_sv: stale) ==
               {:error, :stale_base}

      assert Notes.note_in_vault?(user, vault.id, note.id)
      assert_received {:checked, _, %{outcome: :stale_base}}
    end

    # The web sends the vector of a doc it never held any text for (Engram#3229).
    test "an empty base_sv deletes an empty note, and is refused once it has text",
         %{user: user, vault: vault, note: note} do
      empty = Yex.encode_state_vector!(CrdtBridge.new_doc())
      assert empty == <<0>>

      assert Notes.delete_note_by_id(user, vault, note.id, base_sv: empty) ==
               {:error, :stale_base}

      assert Notes.note_in_vault?(user, vault.id, note.id)

      {:ok, %{id: blank}} = Notes.genesis_crdt_note(user, vault, Ecto.UUID.generate(), "blank.md")
      assert Notes.delete_note_by_id(user, vault, blank, base_sv: empty) == :ok
      refute Notes.note_in_vault?(user, vault.id, blank)
    end

    test "a device ahead of the server deletes", %{user: user, vault: vault, note: note} do
      {device, _} = device_copy(user, vault, note.id)
      {:ok, _} = CrdtTransport.backfill_head(user, vault, note.id)
      CrdtBridge.ingest_plaintext(device, "seen, and an unsent edit here")

      assert Notes.delete_note_by_id(user, vault, note.id,
               base_sv: Yex.encode_state_vector!(device)
             ) == :ok

      assert_received {:checked, _, %{outcome: :ok}}
    end

    test "another device's append after the head was stored: a stale base is refused",
         %{user: user, vault: vault, note: note} do
      {_device, seen} = device_copy(user, vault, note.id)
      {:ok, head} = CrdtTransport.backfill_head(user, vault, note.id)
      assert {:ok, ^head} = CrdtTransport.vector_head(seen)

      edit_elsewhere(user, vault, note.id, "seen, then edited elsewhere")

      assert Notes.delete_note_by_id(user, vault, note.id, base_sv: seen) ==
               {:error, :stale_base}

      assert Notes.note_in_vault?(user, vault.id, note.id)
      assert_received {:checked, _, %{outcome: :stale_base}}
    end

    test "a base_sv that is not a state vector is refused as bad_base",
         %{user: user, vault: vault, note: note} do
      assert Notes.delete_note_by_id(user, vault, note.id, base_sv: <<128, 128, 128, 128, 15>>) ==
               {:error, :bad_base}

      assert Notes.note_in_vault?(user, vault.id, note.id)
      assert_received {:checked, %{duration: d}, %{outcome: :bad_base}} when is_integer(d)
    end

    test "a doc that cannot be read deletes unchecked, tagged unreadable",
         %{user: user, vault: vault, note: note} do
      {_device, seen} = device_copy(user, vault, note.id)
      junk = <<1>> <> :crypto.strong_rand_bytes(12) <> :crypto.strong_rand_bytes(32)

      Engram.Repo.with_tenant!(user.id, fn ->
        Engram.Repo.query!("UPDATE note_bodies SET crdt_ct = $1 WHERE note_id = $2", [
          junk,
          Ecto.UUID.dump!(note.id)
        ])
      end)

      assert Notes.delete_note_by_id(user, vault, note.id, base_sv: seen) == :ok
      refute Notes.note_in_vault?(user, vault.id, note.id)
      assert_received {:checked, _, %{outcome: :unreadable}}
    end

    # A raise inside the check (a DB error mid-rebuild, a bad caller value)
    # still counts and times the check, then propagates unchanged.
    test "a raise inside the check is counted as exception and re-raised",
         %{user: user, vault: vault, note: note} do
      assert_raise FunctionClauseError, fn ->
        Notes.delete_note_by_id(user, vault, note.id, base_sv: :not_a_vector)
      end

      assert_received {:checked, %{duration: d}, %{outcome: :exception}} when is_integer(d)
      refute_received {:checked, _, _}
    end

    test "no base_sv runs no check", %{user: user, vault: vault, note: note} do
      assert Notes.delete_note_by_id(user, vault, note.id) == :ok
      refute_received {:checked, _, _}
    end
  end

  describe "head_marker" do
    # 1, 9, 17 and 25 collide in a small hash table, so yrs encodes their
    # state vector in the order the updates were applied.
    @clients [1, 9, 17, 25]

    test "one state has one head, whatever order its updates arrived in" do
      updates = Map.new(@clients, &{&1, edit_by(&1)})
      fwd = doc_from(updates, @clients)
      rev = doc_from(updates, Enum.reverse(@clients))

      assert Yex.encode_state_vector!(fwd) != Yex.encode_state_vector!(rev)
      assert CrdtTransport.head_marker(fwd) == CrdtTransport.head_marker(rev)
    end

    test "is the head of the doc's state vector" do
      doc = doc_from(%{1 => edit_by(1), 9 => edit_by(9)}, [9, 1])

      assert CrdtTransport.vector_head(Yex.encode_state_vector!(doc)) ==
               {:ok, CrdtTransport.head_marker(doc)}
    end

    # Heads already stored are never recomputed, so a one-client note (most
    # of them) must keep its exact head across the sorted format, or every
    # device would see it change.
    test "a one-client head is byte-identical to the old raw-vector hash" do
      doc = doc_from(%{7 => edit_by(7)}, [7])

      old =
        Base.url_encode64(:crypto.hash(:sha256, Yex.encode_state_vector!(doc)), padding: false)

      assert CrdtTransport.head_marker(doc) == old
    end

    test "a vector that does not decode has no head" do
      assert CrdtTransport.vector_head(<<2, 1, 2>>) == :error
      assert CrdtTransport.vector_head(<<1, 1, 2, 9>>) == :error
    end
  end

  defp edit_by(client_id) do
    doc = Yex.Doc.with_options(%Yex.Doc.Options{client_id: client_id})
    Yex.Text.insert(Yex.Doc.get_text(doc, "t"), 0, "x#{client_id}")
    Yex.encode_state_as_update!(doc)
  end

  defp doc_from(updates, order) do
    doc = Yex.Doc.new()
    Enum.each(order, &Yex.apply_update(doc, Map.fetch!(updates, &1)))
    doc
  end

  # Queries that rebuild the doc: its update log and its stored state.
  defp doc_reads(queries),
    do: Enum.filter(queries, &(&1.sql =~ ~r/crdt_update_log|crdt_ct/))

  defp device_copy(user, vault, note_id) do
    {:ok, %{update: full}} = CrdtTransport.read_delta(user, vault, note_id, nil)
    doc = CrdtBridge.new_doc()
    :ok = Yex.apply_update(doc, full)
    {doc, Yex.encode_state_vector!(doc)}
  end

  defp edit_elsewhere(user, vault, note_id, text) do
    {other, sv} = device_copy(user, vault, note_id)
    CrdtBridge.ingest_plaintext(other, text)
    {:ok, upd} = Yex.encode_state_as_update(other, sv)
    {:ok, _} = CrdtTransport.apply_update(user, vault, note_id, upd)
  end
end
