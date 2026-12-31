defmodule Engram.Notes.BodyDriftAuditCountsTest do
  @moduledoc """
  The plain audit's whole snapshot, in fixed numbers, over notes that hold
  leftover properties. Uses nothing the leftover count added, so it also runs
  against a build from before it: the same numbers there prove that the count's
  code changed none while its switch is off.
  """
  use Engram.DataCase, async: false

  alias Engram.Crypto
  alias Engram.Notes
  alias Engram.Notes.{BodyDriftAudit, CrdtBridge, CrdtRegistry, CrdtUpdateLog}

  @zeros ~w(live gone total met_total total_end counted_under_pressure
            mismatched unexplained tail_only state_only null_state_with_content not_projectable empty
            canvas_blank_with_body frontmatter_lost_comment frontmatter_lost_repeated_key
            frontmatter_lost_number_text frontmatter_lost_other_text at_risk canvas_shown_empty
            canvas_board_only_in_body canvas_board_beside_keys canvas_cards_only_in_body
            property_only_in_body property_and_text_differ properties_unreadable
            properties_only_in_body properties_unshown)
  @walk ~w(live gone total met_total total_end counted_under_pressure)

  setup do
    user = insert(:user)
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Counts", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  # Its text matches the stored body, and its state holds a leftover.
  defp note(user, vault, path) do
    content = "---\ntitle: 1\n---\nb\n"
    {:ok, note} = Notes.upsert_note(user, vault, %{path: path, content: content}, actor: "api")
    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
    CrdtRegistry.terminate_room(note.id)

    doc = CrdtBridge.new_doc()
    :ok = CrdtBridge.ingest_plaintext(doc, content)
    Yex.Map.set(Yex.Doc.get_map(doc, "frontmatter"), "yes", "1")
    {:ok, state} = Yex.encode_state_as_update(doc)
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, note.id)

    Engram.Fixtures.write_note_body!(note.id,
      crdt_state_ciphertext: ct,
      crdt_state_nonce: nonce
    )

    {note, state}
  end

  defp counts(overrides, zeros),
    do:
      zeros
      |> Map.new(&{&1, 0})
      |> Map.merge(%{
        "scanned" => 1,
        "compared" => 1,
        "matched" => 1,
        "tail" => %{"matched" => 0, "mismatched" => 0, "unexplained" => 0},
        "classes" => %{},
        "reasons" => %{},
        "errors" => %{}
      })
      |> Map.merge(overrides)

  test "the plain audit counts what it always did", %{user: user, vault: vault} do
    note(user, vault, "same.md")

    {drifted, _} = note(user, vault, "drifted.md")
    body = "---\ntitle: 1\n---\nother\n"
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: body}, user, drifted.id)

    Engram.Fixtures.write_note_body!(drifted.id,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce
    )

    {tailed, state} = note(user, vault, "tailed.md")
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, tailed.id)

    Engram.Repo.with_tenant!(user.id, fn ->
      Engram.Repo.insert!(%CrdtUpdateLog{
        note_id: tailed.id,
        vault_id: vault.id,
        user_id: user.id,
        update_ciphertext: ct,
        update_nonce: nonce,
        inserted_at: DateTime.utc_now()
      })
    end)

    note(user, vault, "trashed.md")
    :ok = Notes.delete_note(user, vault, "trashed.md")

    assert {:walked, snapshot} =
             BodyDriftAudit.advance(BodyDriftAudit.new(), user_id: user.id, pause_ms: 0)

    assert Map.drop(snapshot, ["cutoff", "begin_by", "last_id"]) ==
             counts(
               %{
                 "live" => 3,
                 "met" => 4,
                 "scanned" => 3,
                 "compared" => 2,
                 "mismatched" => 1,
                 "unexplained" => 1,
                 "at_risk" => 1,
                 "tail" => %{"matched" => 1, "mismatched" => 0, "unexplained" => 0},
                 "classes" => %{"unexplained" => 1},
                 "reasons" => %{"text.text_on_both_sides.since_2026_12" => 1},
                 "trashed" => counts(%{"total" => 1, "no_body" => 0}, @zeros -- @walk)
               },
               @zeros
             )
  end
end
