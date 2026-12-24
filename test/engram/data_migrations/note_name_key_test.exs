defmodule Engram.DataMigrations.NoteNameKeyTest do
  # Prod 2026-12-02: two thirds of live notes predate the `notes_set_name_key`
  # trigger and had no `name_key`, so under names-only reads (release O) they
  # were found at no path (`:not_found` on rename, edit, delete by path). The
  # `note_name_key` ledger keys them, and names-only reads wait on it. The
  # fleet maintenance-pool path of the same pass runs in
  # `MaintenancePoolRegistryTest`, which takes every registered migration.
  use Engram.DataCase, async: false

  setup {Engram.Fixtures, :mid_upgrade_shape}

  alias Engram.DataMigrations
  alias Engram.DataMigrations.NoteNameKey
  alias Engram.Fixtures
  alias Engram.KeylessNotes
  alias Engram.Notes
  alias Engram.Notes.Location
  alias Engram.Repo
  alias Engram.ServiceConfig

  setup do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    Engram.Cache.clear_local(:note_name)
    on_exit(fn -> Engram.Cache.clear_local(:note_name) end)
    %{user: user, vault: vault}
  end

  defp put(u, v, path) do
    {:ok, n} = Notes.upsert_note(u, v, %{"path" => path, "content" => "# x"}, actor: "api")
    n
  end

  defp key(id),
    do: Repo.query!("SELECT name_key FROM notes WHERE id = $1", [Ecto.UUID.dump!(id)]).rows

  # A row written before 20261113100000 that no writer touched since.
  defp unkey!(ids) do
    Repo.query!("ALTER TABLE notes DISABLE TRIGGER notes_set_name_key")

    try do
      Repo.query!("UPDATE notes SET name_key = NULL WHERE id = ANY($1)", [
        Enum.map(ids, &Ecto.UUID.dump!/1)
      ])
    after
      Repo.query!("ALTER TABLE notes ENABLE TRIGGER notes_set_name_key")
    end

    for id <- ids, do: assert([[nil]] = key(id))
  end

  defp names_only_shape! do
    :ok = KeylessNotes.install_shape!()
    :ok = Fixtures.name_live_index!()
    :ok = ServiceConfig.put_override(:path_write_gate, true)
  end

  test "an unkeyed live note is found by its stored path until the ledger is done",
       %{user: u, vault: v} do
    names_only_shape!()
    # Keyed (a stored path key), as every pre-release-N row is.
    ServiceConfig.put_override(:path_write_gate, false)
    n = put(u, v, "A/n.md")
    ServiceConfig.put_override(:path_write_gate, true)

    assert [[true]] =
             Repo.query!("SELECT path_hmac IS NOT NULL FROM notes WHERE id = $1", [
               Ecto.UUID.dump!(n.id)
             ]).rows

    unkey!([n.id])
    ServiceConfig.put_override(:note_name_key_ledger, :read)

    # The projection's rename (`ProjectVaultIndex.rename/5`): :not_found under
    # names-only reads, since the row has no name key.
    assert {:ok, _} = Notes.rename_note(u, v, "A/n.md", "A/m.md", index: :skip, note_id: n.id)
    refute Location.names_only?()

    ServiceConfig.put_override(:note_name_key_ledger, :done)
    assert Location.names_only?()
  end

  # Staging: a reopen (the daily re-verify found NULL keys) left
  # `names_only?/0` true for the ledger cache's TTL, so the rows it reopened
  # for were found at no path. The reopen evicts it on every node.
  test "a reopen ends names-only reads at once" do
    names_only_shape!()
    ServiceConfig.put_override(:note_name_key_ledger, :read)
    :ok = DataMigrations.mark_done(NoteNameKey.name(), NoteNameKey.version())
    assert Location.names_only?()

    :ok = DataMigrations.reopen(NoteNameKey.name(), NoteNameKey.version())
    refute Location.names_only?()
  end

  test "keys every unkeyed live note, and is done only once none is left", %{user: u, vault: v} do
    a = put(u, v, "A/a.md")
    b = put(u, v, "A/b.md")
    unkey!([a.id, b.id])

    # One-row windows, one row a pass: the first pass keys one and is not done.
    assert {:more, _} = NoteNameKey.run_pass(batch: 1, max_fixed: 1)
    assert Enum.count([a.id, b.id], &(key(&1) == [[nil]])) == 1

    assert {:more, _} = NoteNameKey.run_pass()
    assert :done = NoteNameKey.run_pass()
    for id <- [a.id, b.id], do: assert([[<<_, _::binary>>]] = key(id))

    # Idempotent: a rerun finds nothing and changes no key.
    keys = Enum.map([a.id, b.id], &key/1)
    assert :done = NoteNameKey.run_pass()
    assert Enum.map([a.id, b.id], &key/1) == keys
  end

  test "a note with nothing to key holds nothing open", %{user: u, vault: v} do
    _ = put(u, v, "A/a.md")
    assert :done = NoteNameKey.run_pass()
  end
end
