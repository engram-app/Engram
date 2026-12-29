defmodule Engram.Notes.CrdtTailKeyLossTest do
  @moduledoc """
  A note's newest edits wait in the update log. When the user's key fails to
  load once while they are read, a write must not take the log for empty: it
  would store the text a second time, as new, beside the log's own copy
  (#2373).
  """
  # async: false because the test swaps the global :key_provider.
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.Crypto
  alias Engram.Crypto.DekUnavailableError
  alias Engram.LostKey
  alias Engram.MCP.Handlers
  alias Engram.Notes
  alias Engram.Notes.CrdtBridge
  alias Engram.Notes.CrdtPersistence
  alias Engram.Notes.CrdtTransport
  alias Engram.Repo
  alias Engram.Workers.CheckpointNote

  @path "a.md"
  @lines ["# Title", "first line", "second line"]
  @body Enum.join(@lines, "\n") <> "\n"

  setup do
    LostKey.use_kms()
    # Every use of the key loads it, so each one can be made to fail.
    LostKey.no_key_cache()
    Mox.set_mox_global()
    LostKey.kms_works()
    :ok
  end

  defp raw(user, id), do: Repo.with_tenant!(user.id, fn -> Engram.Fixtures.raw_note!(id) end)

  # `:none`: no snapshot yet. `:blank`: the snapshot of an empty note. `:text`:
  # a snapshot of the first line, the rest in the log.
  defp note!(shape) do
    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "V", Ecto.UUID.generate())
    stored = if shape == :text, do: "# Title\n", else: ""

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => @path, "content" => stored}, actor: "api")

    if shape == :none do
      Repo.with_tenant!(user.id, fn ->
        Engram.Fixtures.write_note_body!(note.id,
          crdt_state_ciphertext: nil,
          crdt_state_nonce: nil
        )
      end)
    end

    {:ok, state} = Crypto.decrypt_crdt_state(raw(user, note.id), user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    {:ok, before} = Yex.encode_state_vector(doc)
    CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), @body)
    {:ok, typed} = Yex.encode_state_as_update(doc, before)
    ids = %{user_id: user.id, vault_id: vault.id, note_id: note.id}
    CrdtPersistence.update_v1(ids, typed, note.id, doc)
    assert text(user, vault, note.id) == @body
    {user, vault, note.id}
  end

  # What a room opened now would show.
  defp text(user, vault, id) do
    Repo.with_tenant!(user.id, fn ->
      {:ok, state} = Crypto.decrypt_crdt_state(Engram.Fixtures.raw_note!(id), user)

      {:ok, doc} =
        CrdtPersistence.strict_doc(state, user, id, CrdtPersistence.tail_rows(id, vault.id))

      CrdtBridge.project(doc, @path)
    end)
  end

  defp write(:whole, user, vault),
    do: Notes.upsert_note(user, vault, %{"path" => @path, "content" => @body}, actor: "api")

  # As a client that read the note first: the text it was served, unchanged but
  # for a new last line, with that read's hash.
  defp write(:whole_read, user, vault) do
    {:ok, read} = Notes.get_note(user, vault, @path)

    Notes.upsert_note(
      user,
      vault,
      %{"path" => @path, "content" => read.content <> "new\n", "base_hash" => read.content_hash},
      actor: "api"
    )
  end

  defp write(:append, user, vault),
    do: Handlers.handle("append_to_note", user, vault, %{"path" => @path, "text" => "new"})

  defp write(:edit, user, vault) do
    Handlers.handle("edit_note", user, vault, %{
      "path" => @path,
      "mode" => "replace_text",
      "find" => "second line",
      "replace" => "second line new"
    })
  end

  defp tries(user, n, run) do
    LostKey.lose_key_load(user, :once, n)

    with_log(fn ->
      try do
        run.()
      rescue
        e -> {:raised, e.__struct__}
      end
    end)
    |> elem(0)
  end

  for shape <- [:none, :blank, :text],
      op <- [:whole, :whole_read, :append, :edit],
      # Without a read's hash the server cannot tell which text the writer saw.
      {shape, op} != {:text, :whole} do
    test "#{op} on a note with #{shape} snapshot" do
      replies =
        LostKey.each_lost_key_load(
          &elem(&1, 0),
          :once,
          fn _n -> note!(unquote(shape)) end,
          fn {user, vault, _id} -> write(unquote(op), user, vault) end,
          fn n, {user, vault, id}, reply ->
            now = text(user, vault, id)
            twice = for l <- @lines, length(String.split(now, l)) != 2, do: l
            assert {n, twice, reply, now} == {n, [], reply, now}
          end
        )

      assert length(replies) > 2
    end
  end

  for shape <- [:none, :blank, :text] do
    test "a room never opens without the log's edits, #{shape} snapshot" do
      {user, vault, id} = note!(unquote(shape))
      ids = %{user_id: user.id, vault_id: vault.id, note_id: id}

      for n <- 0..2 do
        doc = Yex.Doc.new()
        result = tries(user, n, fn -> CrdtPersistence.bind(ids, id, doc) end)

        # A later load may fail too, once the doc holds every edit.
        assert match?({:raised, _}, result) or CrdtBridge.project(doc, @path) == @body
        if n == 0, do: assert(result == {:raised, DekUnavailableError})
      end
    end
  end

  for shape <- [:none, :blank, :text] do
    test "a checkpoint and a state read never see a log without its edits, #{shape} snapshot" do
      {user, vault, id} = note!(unquote(shape))

      for n <- 0..3 do
        case tries(user, n, fn -> CheckpointNote.rebuild_detached(user.id, vault.id, id) end) do
          {:ok, token} -> assert CrdtBridge.project(token.doc, @path) == @body
          # Never `:skip`: the job would end with the edits still waiting.
          other -> assert other == {:raised, DekUnavailableError}
        end

        case tries(user, n, fn -> CrdtTransport.read_delta(user, vault, id, nil) end) do
          {:ok, %{update: update}} ->
            {:ok, doc} = CrdtBridge.doc_from_state(update)
            assert CrdtBridge.project(doc, @path) == @body

          other ->
            # Never `:unreadable`: a delete goes ahead on a damaged note.
            assert other in [
                     {:raised, DekUnavailableError},
                     {:error, {:kms_decrypt_failed, :network_error}}
                   ]
        end
      end
    end
  end

  test "a log row that no key opens is skipped, and never comes back" do
    {user, vault, id} = note!(:none)

    Repo.with_tenant!(user.id, fn ->
      Repo.update_all(Engram.Notes.CrdtUpdateLog, set: [update_ciphertext: <<0::256>>])
    end)

    assert {:ok, _} = write(:whole, user, vault)

    Repo.with_tenant!(user.id, fn ->
      {:ok, state} = Crypto.decrypt_crdt_state(Engram.Fixtures.raw_note!(id), user)
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      CrdtPersistence.replay_tail(doc, user, id, vault.id)
      assert CrdtBridge.project(doc, @path) == @body
    end)
  end
end
