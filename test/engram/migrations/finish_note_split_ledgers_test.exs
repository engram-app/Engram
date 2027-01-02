defmodule Engram.Migrations.FinishNoteSplitLedgersTest do
  @moduledoc """
  Migration 20270101230000 finishes the `note_split`, `note_index_state` and
  `note_sizes` data migrations before boot, because this release reads the
  columns they filled with no ledger check (Engram#3055). Each test seeds
  what an install whose ledgers never closed holds, and shows first that
  this release misreads it, so the pass afterwards is the migration's work.

  Run as `engram_app` (RLS enforced) unless a test says otherwise: the
  suite's superuser would pass with no tenant context too.
  """
  # async: false: one test drops a check on `notes`.
  use Engram.DataCase, async: false

  alias Engram.Indexing
  alias Engram.Notes
  alias Engram.Notes.NoteIndexState

  setup_all do
    mod = Engram.MigrationFile.load!("20270101230000_finish_note_split_ledgers_migrate.exs")
    %{mod: mod}
  end

  setup do
    :ok = Engram.Fixtures.keyed_paths!()
    {user, vault} = tenant()
    %{user: user, vault: vault}
  end

  defp tenant do
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    {user, insert(:vault, user: user)}
  end

  defp write!(user, vault, path) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => "body of " <> path},
        actor: "api"
      )

    note
  end

  defp raw(id), do: Ecto.UUID.dump!(id)

  # Lists no source column, so the derive trigger does not fill it back.
  defp unkey!(note) do
    Repo.query!(
      "UPDATE notes SET path_id = NULL, basename_id = NULL, folder_id = NULL, is_folder = NULL WHERE id = $1",
      [raw(note.id)]
    )
  end

  defp chunk!(note, pos, tokens) do
    Repo.query!(
      """
      INSERT INTO chunk_points (note_id, user_id, position, char_start, char_end, token_count, point_id)
      VALUES ($1, $2, $3, 0, 1, $4, $5)
      """,
      [raw(note.id), raw(note.user_id), pos, tokens, raw(Ecto.UUID.generate())]
    )
  end

  defp finish!(mod, opts \\ []) do
    Repo.query!("SET LOCAL SESSION AUTHORIZATION engram_app")

    try do
      mod.finish(Repo, opts)
    after
      Repo.query!("SET LOCAL SESSION AUTHORIZATION DEFAULT")
    end
  end

  defp close!(ledgers),
    do: for({n, v} <- ledgers, do: :ok = Engram.DataMigrations.mark_done(n, v))

  # Every row version a second run would replace.
  defp versions do
    for t <- ~w(notes note_bodies note_index_state), into: %{} do
      {t, Repo.query!("SELECT ctid::text FROM #{t} ORDER BY 1").rows}
    end
  end

  defp state(note), do: Repo.get(NoteIndexState, note.id, skip_tenant_check: true)

  defp sizes(note) do
    %{rows: [row]} =
      Repo.query!(
        """
        SELECT s.note_live, s.content_bytes, s.state_bytes, s.has_state, b.envelope_legacy,
               octet_length(b.content_ct)
        FROM note_index_state s JOIN note_bodies b ON b.note_id = s.note_id WHERE s.note_id = $1
        """,
        [raw(note.id)]
      )

    row
  end

  test "notes with no keys are found by path again, in every window of every user", ctx do
    %{user: u, vault: v, mod: mod} = ctx
    {u2, v2} = tenant()
    mine = for i <- 1..5, do: {u, v, write!(u, v, "Dir/n#{i}.md")}
    all = [{u2, v2, write!(u2, v2, "other.md")} | mine]
    for {_, _, n} <- all, do: unkey!(n)
    seqs = Repo.query!("SELECT id, seq FROM notes ORDER BY id").rows

    for {user, vault, n} <- all do
      assert Notes.note_ids_for_paths(user, vault, [n.path]) == %{}, "found before the migration"
    end

    assert :ok = finish!(mod, window: 2)

    for {user, vault, n} <- all do
      assert Notes.note_ids_for_paths(user, vault, [n.path]) == %{n.path => n.id}
      assert {:ok, %{content: content}} = Notes.get_note(user, vault, n.path)
      assert content == "body of " <> n.path
    end

    # A catch-up, not a write: no seq moves.
    assert Repo.query!("SELECT id, seq FROM notes ORDER BY id").rows == seqs
  end

  test "a missing state row comes back with its counters, a drifted one is fixed", ctx do
    %{user: u, vault: v, mod: mod} = ctx
    [missing, drifted] = for p <- ["a.md", "b.md"], do: write!(u, v, p)
    for n <- [missing, drifted], pos <- 0..2, do: chunk!(n, pos, 10)
    Repo.query!("DELETE FROM note_index_state WHERE note_id = $1", [raw(missing.id)])
    Repo.query!("UPDATE note_index_state SET points = 99 WHERE note_id = $1", [raw(drifted.id)])
    assert Indexing.point_count(u.id) == 99

    assert :ok = finish!(mod)

    assert Indexing.point_count(u.id) == 6
    for n <- [missing, drifted], do: assert(%{points: 3, len_rows: 3, len_sum: 30} = state(n))
  end

  test "sizes and liveness are filled, trash included", ctx do
    %{user: u, vault: v, mod: mod} = ctx
    live = write!(u, v, "live.md")
    gone = write!(u, v, "gone.md")
    :ok = Notes.delete_note(u, v, "gone.md")

    Repo.query!("ALTER TABLE note_bodies DISABLE TRIGGER note_bodies_sizes")

    Repo.query!(
      "UPDATE note_bodies SET content_bytes = NULL, state_bytes = NULL, envelope_legacy = NULL"
    )

    Repo.query!("ALTER TABLE note_bodies ENABLE TRIGGER note_bodies_sizes")

    Repo.query!(
      "UPDATE note_index_state SET note_live = NULL, content_bytes = NULL, state_bytes = NULL, has_state = NULL"
    )

    assert NoteIndexState.live_totals_by_vault() |> Repo.all(skip_tenant_check: true) == []

    assert :ok = finish!(mod)

    assert [true, bytes, _, has_state, false, stored] = sizes(live)
    # `nonce field (13) || ciphertext || tag (16)`.
    assert bytes == stored - 13 - 16
    assert is_boolean(has_state)
    assert [false | _] = sizes(gone)

    assert [%{} = totals] =
             NoteIndexState.live_totals_by_vault() |> Repo.all(skip_tenant_check: true)

    assert totals.vault_id == v.id
  end

  # Any UPDATE of such a note fails the NOT VALID check. As the table's owner
  # (the suite's role): `engram_app` cannot alter it, the migrator can.
  test "a live note with no folder reference is filled, and the check stays", ctx do
    %{user: u, vault: v, mod: mod} = ctx
    note = write!(u, v, "Dir/n.md")
    name = "notes_live_folder_ref_check"

    check = fn ->
      Repo.query!(
        "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'notes'::regclass AND conname = $1",
        [name]
      ).rows
    end

    [[text]] = check.()
    not_valid = String.replace_suffix(text, " NOT VALID", "") <> " NOT VALID"
    Engram.LegacyNullRefs.allow!()
    Repo.query!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [raw(note.id)])
    unkey!(note)
    Repo.query!("ALTER TABLE notes ADD CONSTRAINT #{name} #{not_valid}")

    assert :ok = mod.finish(Repo)

    assert [[false]] =
             Repo.query!("SELECT is_folder FROM notes WHERE id = $1", [raw(note.id)]).rows

    assert check.() == [[not_valid]]
  end

  test "a second run writes nothing", ctx do
    %{user: u, vault: v, mod: mod} = ctx
    for i <- 1..3, do: unkey!(write!(u, v, "n#{i}.md"))
    assert :ok = finish!(mod)
    before = versions()
    assert :ok = finish!(mod)
    assert versions() == before
  end

  test "closed ledgers: one read and nothing else; any one open, the walk runs", ctx do
    %{user: u, vault: v, mod: mod} = ctx
    note = write!(u, v, "n.md")
    unkey!(note)
    # v1 of `note_index_state` closed before the counters had their trigger.
    close!([{"note_split", 1}, {"note_index_state", 2}, {"note_sizes", 1}])

    {_, queries} = Engram.QueryRecorder.record(fn -> mod.finish(Repo) end)
    assert [%{sql: sql}] = Enum.filter(queries, &(&1.pid == self()))
    assert sql =~ "data_migrations"

    Repo.query!("UPDATE data_migrations SET version = 1 WHERE name = 'note_index_state'")
    assert :ok = finish!(mod)

    assert [[false]] =
             Repo.query!("SELECT is_folder FROM notes WHERE id = $1", [raw(note.id)]).rows
  end

  # A fresh install migrates with no users; the triggers key every later note.
  test "no users: nothing to do", %{mod: mod} do
    Repo.query!("DELETE FROM users")
    assert :ok = finish!(mod)
  end
end
