defmodule Engram.Crypto.DekRotationKeylessTest do
  @moduledoc """
  A key rotation on prod's row shape: a live note stores its name and its
  folder's id, and no path (`notes.path_*` contracted, `notes_name_live`
  built). Finding such a note by path needs its name keys and its folder's
  keys to be under the same key as the name itself, so every test ends with
  `assert_keys_fit!/3` and a lookup by path, after a rotation run straight
  through and after one that stopped and was run again.
  """
  use Engram.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Engram.Crypto
  alias Engram.Crypto.{Envelope, NameKeys, UserDekRotation}
  alias Engram.Fixtures
  alias Engram.Folders
  alias Engram.Folders.Folder
  alias Engram.Notes
  alias Engram.Notes.{Name, Note}
  alias Engram.Repo

  @live %{
    "Root.md" => "at the root",
    "Plain/Live.md" => "in a folder",
    "Moved/Sub/Deep.md" => "under a moved folder",
    "Plain/Old.md" => "old format"
  }
  @trashed "Plain/Trashed.md"

  setup do
    Engram.ServiceConfig.put_override(:legacy_filter_fields, false)
    Fixtures.path_contract!()
    Fixtures.name_live_index!()

    {:ok, user} = Fixtures.user_with_dek_fixture(dek_version: 1)
    vault = Fixtures.insert_vault!(user, "Keyless")

    for {path, text} <- @live, do: write!(user, vault, before_move(path), text)
    write!(user, vault, @trashed, "in the trash")

    {:ok, _} = Notes.rename_folder_uncascaded(user, vault, "Before", "Moved")
    op_id = Ecto.UUID.generate()
    :ok = Notes.delete_note(user, vault, @trashed, op_id: op_id)
    old_format!(user, vault, "Plain/Old.md")

    # The shape under test, or every assertion below is about another one.
    assert [_, _, _, _] = live = live_notes(user)
    assert Enum.all?(live, &(is_nil(&1.path_ciphertext) and &1.folder_ref_id != nil))

    {:ok, user: user, vault: vault, op_id: op_id}
  end

  defp before_move("Moved/" <> rest), do: "Before/" <> rest
  defp before_move(path), do: path

  defp write!(user, vault, path, text) do
    {:ok, _} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => text}, actor: "api")
  end

  # `dek_version` 1: every column of the note, and its folder's name, sealed
  # without a row binding, as before T3.6. The name and the CRDT state came
  # later and are always bound.
  @unbound [
    content: {:content_ciphertext, :content_nonce},
    title: {:title_ciphertext, :title_nonce},
    folder: {:folder_ciphertext, :folder_nonce},
    type: {:type_ciphertext, :type_nonce},
    description: {:description_ciphertext, :description_nonce},
    resource: {:resource_ciphertext, :resource_nonce},
    tags: {:tags_ciphertext, :tags_nonce}
  ]

  defp old_format!(user, vault, path) do
    {:ok, dek} = Crypto.get_dek(user)
    {:ok, %{id: id}} = Notes.get_note(user, vault, path)
    note = Fixtures.raw_note!(id)

    resealed =
      for {column, {ct_field, nonce_field}} <- @unbound,
          ct = Map.get(note, ct_field),
          nonce = Map.get(note, nonce_field),
          {:ok, plain} = Envelope.decrypt(ct, nonce, dek, Crypto.aad_for_row(:notes, column, id)),
          {ct, nonce} = Envelope.encrypt(plain, dek, <<>>),
          pair <- [{ct_field, ct}, {nonce_field, nonce}],
          do: pair

    assert Keyword.has_key?(resealed, :content_ciphertext)
    Fixtures.write_note_body!(id, resealed ++ [dek_version: 1])

    folder = Enum.find(folders(user), &(&1.id == note.folder_ref_id))
    {:ok, segment} = open_folder(folder, dek)
    {ct, nonce} = Envelope.encrypt(segment, dek, <<>>)

    Repo.update_all(
      from(f in Folder, where: f.id == ^folder.id),
      [
        set: [
          name_ciphertext: ct,
          name_nonce: nonce,
          name_stamp: NameKeys.stamp(nonce),
          dek_version: 1
        ]
      ],
      skip_tenant_check: true
    )
  end

  defp folders(user), do: in_tenant(user, from(f in Folder, where: is_nil(f.deleted_at)))

  defp live_notes(user),
    do: in_tenant(user, from(n in Note, where: n.kind == "note" and is_nil(n.deleted_at)))

  defp in_tenant(user, query), do: Repo.with_tenant!(user.id, fn -> Repo.all(query) end)

  defp open_folder(folder, dek) do
    aad =
      if folder.dek_version == 1, do: <<>>, else: Crypto.aad_for_row(:folders, :name, folder.id)

    Envelope.decrypt(folder.name_ciphertext, folder.name_nonce, dek, aad)
  end

  defp fresh(user), do: Repo.get!(Engram.Accounts.User, user.id, skip_tenant_check: true)

  # Every stored key of a name is the one its own ciphertext gives under the
  # user's current key.
  defp assert_keys_fit!(user) do
    {:ok, dek} = Crypto.get_dek(user)
    {:ok, filter_key} = Crypto.dek_filter_key(user)

    names =
      for note <- live_notes(user) do
        assert {:ok, name} =
                 Name.decrypt(:notes, dek, note.id, note.name_ciphertext, note.name_nonce)

        assert note.name_hmac == Name.hmac(filter_key, name)
        assert note.name_ci_hmac == Name.ci_hmac(filter_key, name)
        assert NameKeys.current?(note.name_stamp, note.path_nonce, note.name_nonce)

        assert note.basename_hmac ==
                 Crypto.hmac_field(filter_key, Engram.Links.basename_key(name))

        assert is_nil(note.path_ciphertext)
        assert name_key(note.id) == note.name_ci_hmac <> Ecto.UUID.dump!(note.folder_ref_id)
        name
      end

    assert Enum.sort(names) == @live |> Map.keys() |> Enum.map(&Path.basename/1) |> Enum.sort()

    for folder <- folders(user) do
      assert {:ok, segment} = open_folder(folder, dek)

      assert Folder.name_keys(filter_key, segment, folder.name_nonce) == [
               name_hmac: folder.name_hmac,
               name_ci_hmac: folder.name_ci_hmac,
               name_stamp: folder.name_stamp
             ]
    end
  end

  # Filled by a trigger; the unique index on it is what a lookup by name uses.
  defp name_key(id) do
    %{rows: [[key]]} =
      Repo.query!("SELECT name_key FROM notes WHERE id = $1", [Ecto.UUID.dump!(id)])

    key
  end

  defp assert_all_found!(%{user: user, vault: vault, op_id: op_id}) do
    user = fresh(user)
    assert user.dek_version == 2
    assert_keys_fit!(user)

    for {path, text} <- @live,
        do: assert({:ok, %{content: ^text, path: ^path}} = Notes.get_note(user, vault, path))

    # Another case of the same name finds the note, not a free slot.
    assert {:ok, %{path: "Plain/Live.md"}} =
             Notes.upsert_note(
               user,
               vault,
               %{"path" => "Plain/Live.md", "content" => "written after"},
               actor: "api"
             )

    assert length(live_notes(user)) == map_size(@live)

    assert {:error, :not_found} = Notes.get_note(user, vault, @trashed)
    assert {:ok, _} = Folders.restore_op(user, vault, op_id)
    assert {:ok, %{content: "in the trash"}} = Notes.get_note(user, vault, @trashed)
  end

  test "before any rotation the fixture is found and its keys fit", ctx do
    assert_keys_fit!(fresh(ctx.user))
    assert {:ok, _} = Notes.get_note(ctx.user, ctx.vault, "Moved/Sub/Deep.md")
  end

  test "straight through: every note is found by its path", ctx do
    assert :ok = UserDekRotation.rotate_user(ctx.user.id)
    assert_all_found!(ctx)
  end

  test "twice in a row", ctx do
    assert :ok = UserDekRotation.rotate_user(ctx.user.id)
    assert :ok = UserDekRotation.rotate_user(ctx.user.id)
    assert fresh(ctx.user).dek_version == 3
    assert_keys_fit!(fresh(ctx.user))
    assert {:ok, _} = Notes.get_note(fresh(ctx.user), ctx.vault, "Plain/Old.md")
  end

  # `folders` stops with nothing converted, `notes` with the folders converted,
  # `note_bodies` within a note's own transaction, `vaults` after all of them.
  for table <- ~w(folders notes note_bodies vaults name_terms) do
    test "stopped at #{table} and run again: every note is found by its path", ctx do
      stop_at!(unquote(table))

      assert_raise Postgrex.Error, ~r/stopped by the test/, fn ->
        UserDekRotation.rotate_user(ctx.user.id)
      end

      Repo.query!("DROP TRIGGER stop_rotation ON #{unquote(table)}")
      assert :ok = UserDekRotation.rotate_user(ctx.user.id)
      assert_all_found!(ctx)
    end
  end

  # One note per transaction, stopped at the third: some notes are under the
  # new key and some under the old one when the rerun starts.
  test "stopped between two notes and run again: every note is found by its path", ctx do
    prev = Application.get_env(:engram, UserDekRotation, [])
    Application.put_env(:engram, UserDekRotation, Keyword.put(prev, :chunk_bytes, 1))
    on_exit(fn -> Application.put_env(:engram, UserDekRotation, prev) end)

    third = ctx.user |> live_notes() |> Enum.map(& &1.id) |> Enum.sort() |> Enum.at(2)
    stop_at!("notes", "WHEN (OLD.id = '#{third}')")

    assert_raise Postgrex.Error, ~r/stopped by the test/, fn ->
      UserDekRotation.rotate_user(ctx.user.id)
    end

    {:ok, old_dek} = Crypto.get_dek(fresh(ctx.user))

    opened_by_old =
      for n <- live_notes(ctx.user),
          do:
            match?({:ok, _}, Name.decrypt(:notes, old_dek, n.id, n.name_ciphertext, n.name_nonce))

    assert true in opened_by_old and false in opened_by_old

    Repo.query!("DROP TRIGGER stop_rotation ON notes")
    assert :ok = UserDekRotation.rotate_user(ctx.user.id)
    assert_all_found!(ctx)
  end

  defp stop_at!(table, condition \\ "") do
    Repo.query!("""
    CREATE FUNCTION stop_rotation() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN RAISE EXCEPTION 'stopped by the test'; END $$
    """)

    on = if condition == "", do: "INSERT OR UPDATE OR DELETE", else: "UPDATE"

    Repo.query!(
      "CREATE TRIGGER stop_rotation BEFORE #{on} ON #{table} " <>
        "FOR EACH ROW #{condition} EXECUTE FUNCTION stop_rotation()"
    )
  end
end
