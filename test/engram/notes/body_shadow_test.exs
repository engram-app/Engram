defmodule Engram.Notes.BodyShadowTest do
  @moduledoc """
  B1 shadow compare: a sampled body read derives the text from the CRDT
  state and classifies it against `content_ct` with the drift audit's
  classifier, emits a count by class, warns on `:unexplained` with an HMAC
  id only, and never changes what the read returns.
  """
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.Notes
  alias Engram.Notes.{BodyShadow, CrdtRegistry, CrdtUpdateLog}
  alias Engram.ServiceConfig

  @event [:engram, :notes, :body_shadow]
  @bad_row [:engram, :notes, :crdt_derive_bad_row]

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Shadow", Ecto.UUID.generate())

    me = self()
    id = "body-shadow-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      id,
      [@event, @bad_row],
      fn event, measurements, meta, _ -> send(me, {event, measurements, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    %{user: user, vault: vault}
  end

  defp note(user, vault, path, content) do
    {:ok, note} = Notes.upsert_note(user, vault, %{path: path, content: content}, actor: "api")
    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
    CrdtRegistry.terminate_room(note.id)
    note
  end

  # Re-seal a different body into content_ct behind the writers' back.
  defp drift!(user, note_id, text) do
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: text}, user, note_id)

    Engram.Fixtures.write_note_body!(note_id,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce
    )
  end

  defp tail_row!(user, vault, note_id, update) do
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update, user, note_id)

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.insert!(%CrdtUpdateLog{
          note_id: note_id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct,
          update_nonce: nonce,
          inserted_at: DateTime.utc_now()
        })
      end)
  end

  describe "compare/2" do
    test "a body that matches its state", %{user: user, vault: vault} do
      n = note(user, vault, "A/Same.md", "---\ntitle: Hi\n---\nbody\n")

      assert BodyShadow.compare(user, n.id) == :match
      assert_received {@event, %{count: 1}, %{class: :match, kind: :text, tail: :no_tail}}
    end

    test "a pre-#2579 duplicated-key body is frontmatter_format_only", %{user: user, vault: vault} do
      n = note(user, vault, "A/Dup.md", "---\ntitle: Hi\nreviewed: true\n---\nbody\n")
      drift!(user, n.id, "---\ntitle: Hi\nreviewed: true\ntitle: Hi\nreviewed: true\n---\nbody\n")

      assert BodyShadow.compare(user, n.id) == :frontmatter_format_only
      assert_received {@event, _, %{class: :frontmatter_format_only, kind: :text}}
    end

    test "a drifted body is unexplained: warned with an HMAC id only, no text",
         %{user: user, vault: vault} do
      n = note(user, vault, "B/Drift.md", "the real body\n")
      drift!(user, n.id, "SECRET drifted body\n")

      log = capture_log(fn -> assert BodyShadow.compare(user, n.id) == :unexplained end)

      assert log =~ "body shadow unexplained mismatch"
      assert log =~ HMAC.hash_id(n.id)
      refute log =~ n.id
      refute log =~ "SECRET"
      refute log =~ "real body"
      refute log =~ "Drift.md"
      assert_received {@event, _, %{class: :unexplained, kind: :text, tail: :no_tail}}
    end

    test "a non-projectable note is not compared", %{user: user, vault: vault} do
      n = note(user, vault, "C/data.txt", "plain\n")

      assert BodyShadow.compare(user, n.id) == :other
      assert_received {@event, _, %{class: :other, kind: :other}}
    end

    test "a state that decrypts but will not decode is counted as a bad row",
         %{user: user, vault: vault} do
      n = note(user, vault, "D/Bad.md", "x\n")
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(<<0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>, user, n.id)
      Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)

      log = capture_log(fn -> assert BodyShadow.compare(user, n.id) == :unsafe end)

      assert log =~ "crdt derive bad row"
      refute log =~ n.id
      assert_received {@bad_row, %{count: 1}, %{reason: :unsafe}}
      assert_received {@event, _, %{class: :unsafe}}
    end

    test "a tail note compares its state and counts its bad tail rows",
         %{user: user, vault: vault} do
      n = note(user, vault, "E/Tail.md", "tail body\n")
      tail_row!(user, vault, n.id, <<1>>)

      log = capture_log(fn -> assert BodyShadow.compare(user, n.id) == :match end)

      assert log =~ "crdt derive bad row"
      assert_received {@event, _, %{class: :match, tail: :tail}}
      assert_received {@bad_row, %{count: 1}, %{reason: :tail_skipped}}
    end

    test "a note in the trash is trashed, one that is not there not_found",
         %{user: user, vault: vault} do
      n = note(user, vault, "G/Trash.md", "trash\n")
      :ok = Notes.delete_note(user, vault, "G/Trash.md")

      assert BodyShadow.compare(user, n.id) == :trashed
      assert_received {@event, %{count: 1}, %{class: :trashed, kind: :unknown}}

      assert BodyShadow.compare(user, Ecto.UUID.generate()) == :not_found
      assert_received {@event, %{count: 1}, %{class: :not_found, kind: :unknown}}
    end
  end

  describe "maybe_sample/2 on the read path" do
    test "off by default: a read starts no compare", %{user: user, vault: vault} do
      n = note(user, vault, "F/Off.md", "off\n")

      assert {:ok, _} = Notes.get_note_by_id(user, vault, n.id)
      refute_received {@event, _, _}
    end

    test "sampled reads compare in a task and still return content_ct",
         %{user: user, vault: vault} do
      n = note(user, vault, "F/On.md", "---\ntitle: Hi\nreviewed: true\n---\nbody\n")
      dup = "---\ntitle: Hi\nreviewed: true\ntitle: Hi\nreviewed: true\n---\nbody\n"
      drift!(user, n.id, dup)
      ServiceConfig.put_override(:body_shadow_permille, 1000)

      assert {:ok, read} = Notes.get_note_by_id(user, vault, n.id)
      assert read.content == dup, "B1 never switches a read"
      assert_receive {@event, _, %{class: :frontmatter_format_only}}, 5_000
    end

    test "a note without a decrypted body is never sampled", %{user: user} do
      ServiceConfig.put_override(:body_shadow_permille, 1000)

      assert :ok = BodyShadow.maybe_sample(%Engram.Notes.Note{id: Ecto.UUID.generate()}, user)
      refute_receive {@event, _, _}, 100
    end
  end
end
