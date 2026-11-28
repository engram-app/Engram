defmodule Engram.Notes.LocationReadSwitchTest do
  # Release M: a note's path is read from its folder row plus its name
  # (`Engram.Notes.Location`), the stored `path_*` only as the fallback.
  #
  # Release N writes live notes with no `path_*` (L's v5 CHECK allows it);
  # M is N's rollback target, so M must show such a row at its derived path
  # and find it there. A row whose derived path disagrees with its stored
  # path (drift) is shown and found where L shows it, so M and L never
  # disagree on a row L can read. Every fallback is counted
  # (`[:engram, :location, :read]`).
  #
  # async: false: the ledger answer is a node-wide cache entry, and the
  # CHECK swap below takes a table lock.
  use Engram.DataCase, async: false

  alias Engram.Crypto
  alias Engram.Crypto.NameKeys
  alias Engram.Folders.Rows
  alias Engram.Notes
  alias Engram.Notes.{Location, Note}
  alias Engram.Repo

  setup do
    # L's v5 shape (a live note may lack path_hmac when it has a name
    # address) is an owner boot step, not a migration; in this sandbox
    # transaction drop v4 so N-shaped rows can be written.
    Repo.query!("ALTER TABLE notes DROP CONSTRAINT IF EXISTS notes_kind_shape_v4_check")

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)
    note = note!(user, vault, "A/B/x.md")

    me = self()
    handler = "location-read-#{System.unique_integer()}"

    :telemetry.attach(
      handler,
      [:engram, :location, :read],
      fn _, counts, _, _ -> send(me, {:location_read, counts}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    %{user: user, vault: vault, note: note}
  end

  defp note!(user, vault, path) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => path}, actor: "api")

    note
  end

  defp sql!(sql, params), do: Repo.query!(sql, params)
  defp dump(id), do: Ecto.UUID.dump!(id)

  # Release N's write shape: no stored path, the name stamp anchored on the
  # name's own nonce.
  defp keyless!(id) do
    sql!(
      "UPDATE notes SET path_hmac = NULL, path_ciphertext = NULL, path_nonce = NULL, " <>
        "name_stamp = name_nonce || $2 WHERE id = $1",
      [dump(id), NameKeys.version()]
    )
  end

  defp row(user, id) do
    Repo.with_tenant!(user.id, fn ->
      Repo.one!(
        from(n in Note,
          where: n.id == ^id,
          select:
            map(
              n,
              ^[:id, :vault_id, :deleted_at, :path_ciphertext, :dek_version | Location.fields()]
            )
        )
      )
    end)
  end

  defp shown(user, id), do: Location.paths(user, [row(user, id)])[id]

  defp folder_id(user, vault, path),
    do: Repo.with_tenant!(user.id, fn -> Rows.ids_by_path(user, vault.id, [path]) end)[path]

  defp counts do
    receive do
      {:location_read, counts} -> counts
    after
      0 -> flunk("no [:engram, :location, :read] event")
    end
  end

  describe "output" do
    test "a consistent note in an unmoved vault is shown at its derived path",
         %{user: u, note: note} do
      assert shown(u, note.id) == "A/B/x.md"
      assert %{derived: 1, not_derivable: 0, chain_broken: 0, drift: 0} = counts()
    end

    test "a note with no stored path is shown at its folder row and name", %{user: u, note: n} do
      keyless!(n.id)
      assert shown(u, n.id) == "A/B/x.md"
      assert %{derived: 1} = counts()
    end

    test "a root note with no stored path is shown at its name", %{user: u, vault: v} do
      root = note!(u, v, "r.md")
      keyless!(root.id)
      assert shown(u, root.id) == "r.md"
    end

    test "put_paths shows a decrypted note with no stored path at its derived path",
         %{user: u, note: n} do
      keyless!(n.id)

      {:ok, note} =
        Repo.with_tenant!(u.id, fn -> Repo.get!(Note, n.id) end)
        |> Crypto.maybe_decrypt_note_fields(u)

      assert [%{path: "A/B/x.md", folder: "A/B"}] = Location.put_paths(u, [note])
    end

    test "a note with a stale name stamp falls back to its stored path, counted",
         %{user: u, note: n} do
      sql!("UPDATE notes SET name_stamp = NULL WHERE id = $1", [dump(n.id)])
      assert shown(u, n.id) == "A/B/x.md"
      assert %{derived: 0, not_derivable: 1} = counts()
    end

    test "a drift row is shown at its stored path, as L shows it, counted",
         %{user: u, vault: v, note: n} do
      _ = note!(u, v, "Z/z.md")

      sql!("UPDATE notes SET folder_ref_id = $2 WHERE id = $1", [
        dump(n.id),
        dump(folder_id(u, v, "Z"))
      ])

      assert shown(u, n.id) == "A/B/x.md"
      assert %{derived: 0, drift: 1} = counts()
    end

    # Its own folder row's delete releases the reference (the
    # `folders_release_refs` trigger), so break the chain one level up.
    test "a note whose chain is broken falls back to its stored path, counted",
         %{user: u, vault: v, note: n} do
      sql!("UPDATE folders SET deleted_at = now() WHERE id = $1", [dump(folder_id(u, v, "A"))])
      assert shown(u, n.id) == "A/B/x.md"
      assert %{derived: 0, chain_broken: 1} = counts()
    end
  end

  describe "lookup" do
    test "a note with no stored path is found at its derived path", %{user: u, vault: v, note: n} do
      keyless!(n.id)
      assert {:ok, %{id: id, path: "A/B/x.md"}} = Notes.get_note(u, v, "A/B/x.md")
      assert id == n.id
      assert Notes.note_exists?(u, v, "A/B/x.md")
      refute Notes.note_exists?(u, v, "A/B/y.md")
    end

    test "a root note with no stored path is found at its name", %{user: u, vault: v} do
      root = note!(u, v, "r.md")
      keyless!(root.id)
      assert {:ok, %{id: id}} = Notes.get_note(u, v, "r.md")
      assert id == root.id
    end

    test "a push to the derived path of a note with no stored path updates it",
         %{user: u, vault: v, note: n} do
      keyless!(n.id)

      assert {:ok, %{id: id}} =
               Notes.upsert_note(u, v, %{"path" => "A/B/x.md", "content" => "new"}, actor: "api")

      assert id == n.id
    end

    test "a drift row is not found at its derived path", %{user: u, vault: v, note: n} do
      _ = note!(u, v, "Z/z.md")

      sql!("UPDATE notes SET folder_ref_id = $2 WHERE id = $1", [
        dump(n.id),
        dump(folder_id(u, v, "Z"))
      ])

      assert {:error, :not_found} = Notes.get_note(u, v, "Z/x.md")
      assert {:ok, %{id: id}} = Notes.get_note(u, v, "A/B/x.md")
      assert id == n.id
    end
  end
end
