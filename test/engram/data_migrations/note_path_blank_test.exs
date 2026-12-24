defmodule Engram.DataMigrations.NotePathBlankTest do
  # T2d (Engram#3047): live notes still carrying a stored path are rewritten
  # to release N's keyless shape; tombstones and markers keep their paths.
  # The fleet maintenance-pool path of the same pass runs in
  # `MaintenancePoolRegistryTest`, which takes every registered migration.
  use Engram.DataCase, async: false

  setup {Engram.Fixtures, :mid_upgrade_shape}
  use Oban.Testing, repo: Engram.Repo

  alias Engram.Crypto.NameKeys
  alias Engram.DataMigrations
  alias Engram.DataMigrations.NotePathBlank
  alias Engram.Fixtures
  alias Engram.KeylessNotes
  alias Engram.Notes
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Workers.DataMigrationsRunner

  setup do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    :ok = KeylessNotes.install_shape!()
    # The test DB never runs release P's drop; the pass waits for it
    # (`contracted!/0`). Writes before that store paths, as every live note
    # written before release N's write stop does.
    %{user: user, vault: vault}
  end

  defp contracted!, do: ServiceConfig.put_override(:path_contracted, true)

  # Keyed, as every live note written before release N's write stop is
  # (`:path_write_gate` is false in the test config, `:path_contracted`
  # unset until `contracted!/0`).
  defp put(u, v, path) do
    {:ok, n} = Notes.upsert_note(u, v, %{"path" => path, "content" => "# x"}, actor: "api")
    n
  end

  defp shape(id) do
    %{rows: [[hmac, ct, nonce, path_id, stamp_on_name, name_key]]} =
      Repo.query!(
        "SELECT path_hmac, path_ciphertext, path_nonce, path_id, " <>
          "name_stamp = name_nonce || $2::bytea, name_key FROM notes WHERE id = $1",
        [Ecto.UUID.dump!(id), NameKeys.version()]
      )

    keyed? = Enum.all?([hmac, ct, nonce, path_id], &is_binary/1)
    keyless? = Enum.all?([hmac, ct, nonce, path_id], &is_nil/1)

    cond do
      keyless? and stamp_on_name and is_binary(name_key) -> :keyless
      keyed? -> :keyed
      true -> {:mixed, [hmac, ct, nonce, path_id, stamp_on_name, name_key]}
    end
  end

  test "a legacy (dek_version 1) note keeps its stored path", %{user: u, vault: v} do
    n = put(u, v, "A/n.md")
    Repo.query!("UPDATE notes SET dek_version = 1 WHERE id = $1", [Ecto.UUID.dump!(n.id)])
    contracted!()
    ServiceConfig.put_override(:note_path_blank, true)

    assert :done = NotePathBlank.run_pass()
    assert shape(n.id) == :keyed
  end

  test "ships off: the runner writes nothing until the owner switches it on",
       %{user: u, vault: v} do
    n = put(u, v, "A/n.md")
    contracted!()
    refute NotePathBlank.enabled?()

    assert :ok = perform_job(DataMigrationsRunner, %{})
    assert shape(n.id) == :keyed
    refute DataMigrations.done?(NotePathBlank.name(), NotePathBlank.version())

    ServiceConfig.put_override(:note_path_blank, true)
    assert NotePathBlank.enabled?()
  end

  test "before the notes path contract it writes nothing", %{user: u, vault: v} do
    n = put(u, v, "A/n.md")

    assert {:more, contract_pending: 1} = NotePathBlank.run_pass()
    assert shape(n.id) == :keyed
  end

  test "blanks live notes, keeps tombstones, and each note reads at the same path",
       %{user: u, vault: v} do
    a = put(u, v, "A/a.md")
    b = put(u, v, "A/B/b.md")
    root = put(u, v, "root.md")
    gone = put(u, v, "A/gone.md")
    :ok = Notes.delete_note(u, v, "A/gone.md")
    assert shape(gone.id) == :keyed

    # One-row windows, one row a pass: the first pass blanks one, not done.
    contracted!()
    assert {:more, _} = NotePathBlank.run_pass(batch: 1, max_fixed: 1)
    assert Enum.count([a.id, b.id, root.id], &(shape(&1) == :keyless)) == 1

    assert {:more, _} = NotePathBlank.run_pass()
    assert :done = NotePathBlank.run_pass()

    for n <- [a, b, root], do: assert(shape(n.id) == :keyless)
    # The tombstone keeps its stored path (the shape CHECK needs it).
    assert shape(gone.id) == :keyed

    for {n, path, folder} <- [{a, "A/a.md", "A"}, {b, "A/B/b.md", "A/B"}, {root, "root.md", ""}] do
      assert {:ok, got} = Notes.get_note(u, v, path)
      assert got.id == n.id
      assert got.path == path
      assert got.folder == folder
    end

    # Idempotent.
    assert :done = NotePathBlank.run_pass()
  end

  test "a note whose name is not anchored on its path stays keyed and holds nothing open",
       %{user: u, vault: v} do
    n = put(u, v, "A/n.md")
    # A stale stamp (a previous-release path write): `NoteName`'s work.
    Repo.query!("UPDATE notes SET name_stamp = '\\x00'::bytea || name_stamp WHERE id = $1", [
      Ecto.UUID.dump!(n.id)
    ])

    contracted!()
    assert :done = NotePathBlank.run_pass()
    assert shape(n.id) == :keyed
  end

  test "a note whose folder chain does not open stays keyed", %{user: u, vault: v} do
    n = put(u, v, "A/B/n.md")

    # A cycle: B's chain never reaches a parentless row.
    Repo.query!(
      "UPDATE folders SET parent_id = (SELECT folder_ref_id FROM notes WHERE id = $1) " <>
        "WHERE id = (SELECT parent_id FROM folders WHERE id = " <>
        "(SELECT folder_ref_id FROM notes WHERE id = $1))",
      [Ecto.UUID.dump!(n.id)]
    )

    contracted!()
    assert :done = NotePathBlank.run_pass()
    assert shape(n.id) == :keyed
  end

  test "a user mid DEK rotation is left, and the walk stays open", %{user: u, vault: v} do
    n = put(u, v, "A/n.md")
    contracted!()

    Repo.query!("UPDATE users SET dek_rotation_locked_at = now() WHERE id = $1", [
      Ecto.UUID.dump!(u.id)
    ])

    assert {:more, _} = NotePathBlank.run_pass()
    assert shape(n.id) == :keyed

    Repo.query!("UPDATE users SET dek_rotation_locked_at = NULL WHERE id = $1", [
      Ecto.UUID.dump!(u.id)
    ])

    # The walk that left it may still be open on this node; a later one
    # blanks it, and only a clean walk after that is done.
    assert :done = until_done(4)
    assert shape(n.id) == :keyless
  end

  defp until_done(0), do: :gave_up

  defp until_done(n) do
    case NotePathBlank.run_pass() do
      :done -> :done
      {:more, _} -> until_done(n - 1)
    end
  end
end
