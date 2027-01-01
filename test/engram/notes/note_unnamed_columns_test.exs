defmodule Engram.Notes.NoteUnnamedColumnsTest do
  @moduledoc """
  The columns of `notes` that only the `notes_derive_core_keys` trigger fills
  and nothing reads (SQL phase 2 T4b, C7). A struct select names every schema
  field, so a release whose schema names one fails on every note read once it
  is dropped: they stay out of the schema.
  """
  # async: false: the second test holds ACCESS EXCLUSIVE on `notes`.
  use Engram.DataCase, async: false

  alias Engram.Notes.Note

  @unnamed ~w(basename_id tag_ids key_version parse_code link_keys_v content_digest)a

  test "the schema names none of them" do
    assert Enum.filter(@unnamed, &(&1 in Note.__schema__(:fields))) == []
  end

  test "notes are written and read with the columns gone" do
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    # What the release that drops them does, in this test's transaction: the
    # trigger function stops setting them, then they go.
    Repo.query!("""
    CREATE OR REPLACE FUNCTION notes_derive_core_keys() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      NEW.path_id := CASE WHEN length(NEW.path_hmac) >= 16
        THEN encode(substring(NEW.path_hmac FROM 1 FOR 16), 'hex')::uuid END;
      NEW.folder_id := CASE WHEN length(NEW.folder_hmac) >= 16
        THEN encode(substring(NEW.folder_hmac FROM 1 FOR 16), 'hex')::uuid END;
      NEW.type_id := CASE WHEN length(NEW.type_hmac) >= 16
        THEN encode(substring(NEW.type_hmac FROM 1 FOR 16), 'hex')::uuid END;
      NEW.is_folder := NEW.kind = 'folder';
      RETURN NEW;
    END $$
    """)

    for column <- @unnamed, do: Repo.query!("ALTER TABLE notes DROP COLUMN #{column}")

    {:ok, _} =
      Engram.Notes.upsert_note(user, vault, %{"path" => "a.md", "content" => "hello"},
        actor: "api"
      )

    assert {:ok, %{content: "hello"}} = Engram.Notes.get_note(user, vault, "a.md")
  end
end
