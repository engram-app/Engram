defmodule Engram.Notes.NoteSplitTest do
  # Wave 3: the notes_derive_core_keys trigger keeps the narrow core columns
  # in step with every write, `NoteBody.put!/2` (every writer, since the
  # notes_sync_body trigger was dropped) keeps note_bodies in step, and the
  # NoteSplit data migration fills the core columns of rows written before
  # them (their body rows: migration 20261107120000, before boot).
  # Not async: `NoteSplit.run_pass/1` resumes a node-global walk cursor
  # (`IdWindows.heal_pass/4`), which DataCase resets before each sync test.
  use Engram.DataCase, async: false

  alias Engram.DataMigrations
  alias Engram.DataMigrations.NoteSplit
  alias Engram.Notes
  alias Engram.Notes.NoteBody
  alias Engram.QueryRecorder
  alias Engram.Repo
  alias Engram.TableReads
  alias Engram.Workers.DataMigrationsRunner

  setup do
    # R8(e) dropped the columns this file's legacy rows need.
    :ok = Engram.Fixtures.legacy_body_columns!()
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Split", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp write!(user, vault, path, content) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    note
  end

  defp row(id) do
    %{rows: [row], columns: cols} =
      Repo.query!(
        """
        SELECT n.*, b.note_id IS NOT NULL AS has_body, b.content_ct AS b_content,
               b.crdt_ct AS b_crdt, b.crdt_head AS b_head, b.key_version AS b_key,
               b.xmin::text AS b_xmin
        FROM notes n LEFT JOIN note_bodies b ON b.note_id = n.id WHERE n.id = $1
        """,
        [Ecto.UUID.dump!(id)]
      )

    cols |> Enum.zip(row) |> Map.new()
  end

  defp id16(<<head::binary-16, _::binary>>), do: Ecto.UUID.load!(head)
  defp merged(<<_::binary-13>> = nonce, ct), do: nonce <> ct
  defp merged(nonce, ct), do: <<0>> <> nonce <> ct

  # The body holds the envelope the notes row names: whole while the notes
  # ciphertext is set (an older release's row), by its nonce field once
  # writers stop writing it (R8(b2)).
  defp in_step?(body, nonce, nil),
    do: is_binary(body) and binary_part(body, 0, 13) == binary_part(merged(nonce, ""), 0, 13)

  defp in_step?(body, nonce, ct), do: body == merged(nonce, ct)

  test "a note write fills the core keys and its body", %{user: u, vault: v} do
    :ok = Engram.Fixtures.keyed_paths!()
    note = write!(u, v, "Dir/Some Note.md", "---\ntype: idea\ntags: [a, b]\n---\n# T\n\nbody")
    r = row(note.id)

    assert Ecto.UUID.load!(r["path_id"]) == id16(r["path_hmac"])
    # Release Q2: a note carries no folder hash, so no folder id derives.
    assert {r["folder_hmac"], r["folder_id"]} == {nil, nil}
    assert Ecto.UUID.load!(r["basename_id"]) == id16(r["basename_hmac"])
    # Release O writes no link keys, so the trigger derives none.
    assert {r["path_ci_hmac"], r["path_ci_id"], r["path_length"], r["path_len"]} ==
             {nil, nil, nil, nil}

    assert Ecto.UUID.load!(r["type_id"]) == id16(r["type_hmac"])
    assert Enum.map(r["tag_ids"], &Ecto.UUID.load!/1) == Enum.map(r["tags_hmac"], &id16/1)
    assert r["is_folder"] == false
    assert r["key_version"] == r["dek_version"]
    assert r["parse_code"] == 0
    assert r["content_digest"] == Base.decode16!(r["content_hash"], case: :lower)

    assert r["has_body"]
    assert in_step?(r["b_content"], r["content_nonce"], r["content_ciphertext"])
    assert in_step?(r["b_crdt"], r["crdt_state_nonce"], r["crdt_state_ciphertext"])
    assert r["b_key"] == r["dek_version"]
  end

  # Prod's shape: no stored path, so no path id derives; the rest as above.
  test "a write that stores no path fills the other core keys and its body",
       %{user: u, vault: v} do
    note = write!(u, v, "Dir/Some Note.md", "---\ntype: idea\ntags: [a, b]\n---\n# T\n\nbody")
    r = row(note.id)

    assert {r["path_hmac"], r["path_id"]} == {nil, nil}
    assert {r["folder_hmac"], r["folder_id"]} == {nil, nil}
    assert r["name_key"] == r["name_ci_hmac"] <> r["folder_ref_id"]
    assert Ecto.UUID.load!(r["basename_id"]) == id16(r["basename_hmac"])
    assert Ecto.UUID.load!(r["type_id"]) == id16(r["type_hmac"])
    assert Enum.map(r["tag_ids"], &Ecto.UUID.load!/1) == Enum.map(r["tags_hmac"], &id16/1)
    assert r["is_folder"] == false
    assert r["key_version"] == r["dek_version"]
    assert r["content_digest"] == Base.decode16!(r["content_hash"], case: :lower)
    assert r["has_body"]
    assert in_step?(r["b_content"], r["content_nonce"], r["content_ciphertext"])
  end

  test "the body the trigger merged in SQL opens with the app's envelope", %{user: u, vault: v} do
    note = write!(u, v, "open.md", "secret body")
    {:ok, dek} = Engram.Crypto.get_dek(u)
    aad = Engram.Crypto.aad_for_row(:notes, :content, note.id)

    assert {:ok, "secret body"} =
             Engram.Crypto.Envelope.decrypt(row(note.id)["b_content"], nil, dek, aad)
  end

  test "a content edit rewrites the body; a write without one leaves it alone", %{
    user: u,
    vault: v
  } do
    note = write!(u, v, "edit.md", "one")
    before = row(note.id)

    write!(u, v, "edit.md", "two")
    edited = row(note.id)
    assert in_step?(edited["b_content"], edited["content_nonce"], edited["content_ciphertext"])
    refute edited["b_content"] == before["b_content"]

    %{num_rows: 1} =
      Repo.query!("UPDATE notes SET mtime_at = now() WHERE id = $1", [Ecto.UUID.dump!(note.id)])

    assert row(note.id)["b_xmin"] == edited["b_xmin"]
  end

  test "the head reset and a head stamp reach the body", %{user: u, vault: v} do
    note = write!(u, v, "head.md", "x")
    head = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    id = Ecto.UUID.dump!(note.id)

    Repo.query!("UPDATE notes SET crdt_head = $2 WHERE id = $1", [id, head])
    NoteBody.sync!(note.id, [:crdt_head])
    assert row(note.id)["b_head"] == Base.url_decode64!(head, padding: false)

    Repo.query!("UPDATE notes SET crdt_head = NULL WHERE id = $1", [id])
    NoteBody.sync!(note.id, [:crdt_head])
    assert row(note.id)["b_head"] == nil
  end

  test "a folder marker gets keys and no body", %{user: u, vault: v} = ctx do
    :ok = Engram.Fixtures.marker_rows(ctx)
    {:ok, _} = Notes.create_folder_marker(u, v, "Marked")

    %{rows: [[is_folder, has_body]]} =
      Repo.query!(
        """
        SELECT n.is_folder, EXISTS (SELECT 1 FROM note_bodies b WHERE b.note_id = n.id)
        FROM notes n WHERE n.vault_id = $1 AND n.kind = 'folder'
        """,
        [Ecto.UUID.dump!(v.id)]
      )

    assert is_folder
    refute has_body
  end

  test "a malformed source derives NULL instead of failing the write", %{user: u, vault: v} do
    :ok = Engram.Fixtures.keyed_paths!()
    note = write!(u, v, "odd.md", "x")
    id = Ecto.UUID.dump!(note.id)

    Repo.query!(
      "UPDATE notes SET content_hash = 'not hex', crdt_head = 'short', link_keys_stamp = '\\x00' WHERE id = $1",
      [id]
    )

    NoteBody.sync!(note.id, [:crdt_head])
    r = row(note.id)
    assert r["content_digest"] == nil
    assert r["b_head"] == nil
    assert r["link_keys_v"] == 0
  end

  test "link_keys_v reads the stamp's Unicode version for the current path", %{
    user: u,
    vault: v
  } do
    note = write!(u, v, "links.md", "x")
    r = row(note.id)
    [major, minor | _] = String.split(Engram.Links.link_keys_version(), ".")
    expected = String.to_integer(major) * 100 + String.to_integer(minor)

    if r["link_keys_stamp"],
      do: assert(r["link_keys_v"] == expected),
      else: assert(r["link_keys_v"] == nil)
  end

  test "the pre-boot split copies a merged column (NULL nonce) as its bytes", %{
    user: u,
    vault: v
  } do
    note = write!(u, v, "merged.md", "x")
    id = Ecto.UUID.dump!(note.id)
    merged = <<1>> <> :crypto.strong_rand_bytes(40)

    Repo.query!(
      "UPDATE notes SET content_ciphertext = $2, content_nonce = NULL WHERE id = $1",
      [id, merged]
    )

    Repo.query!("DELETE FROM note_bodies WHERE note_id = $1", [id])
    Engram.Fixtures.complete_split!()
    assert row(note.id)["b_content"] == merged
  end

  describe "NoteSplit" do
    test "fills rows written before the triggers, then reports done", %{user: u, vault: v} do
      :ok = Engram.Fixtures.keyed_paths!()
      a = write!(u, v, "a.md", "a")
      b = write!(u, v, "b.md", "b")

      # What a pre-trigger row looks like. Lists no source column, so the
      # derive trigger does not fire.
      for n <- [a, b] do
        Repo.query!("UPDATE notes SET path_id = NULL, is_folder = NULL WHERE id = $1", [
          Ecto.UUID.dump!(n.id)
        ])
      end

      seqs = Enum.map([a, b], &row(&1.id)["seq"])

      assert {:more, rows: 2} = NoteSplit.run_pass()

      for n <- [a, b] do
        assert row(n.id)["is_folder"] == false
        assert Ecto.UUID.load!(row(n.id)["path_id"]) == id16(row(n.id)["path_hmac"])
      end

      # A catch-up, not a write: no seq moves.
      assert Enum.map([a, b], &row(&1.id)["seq"]) == seqs

      assert :done = NoteSplit.run_pass()
    end

    # Since R8(c) a body row is the pre-boot migration's to insert (the
    # `notes` ciphertexts it copies from go away in R8(d)). A note still
    # without one is a fault: the ledger stays open (the stuck alert names
    # it) instead of closing over a note that reads empty.
    test "a note with no body row keeps the ledger open and is not filled", %{
      user: u,
      vault: v
    } do
      note = write!(u, v, "nobody.md", "x")
      Repo.query!("DELETE FROM note_bodies WHERE note_id = $1", [Ecto.UUID.dump!(note.id)])

      refute NoteSplit.run_pass() == :done
      refute NoteSplit.run_pass() == :done
      refute row(note.id)["has_body"]
    end

    # Drift is REPORTED, never repaired: the release that stops writing the
    # notes body columns runs beside this one, and there the body row is the
    # newer side. A body newer than notes must survive a pass untouched, and
    # the pass still closes the ledger (the Keys ids do not depend on it).
    test "a body row newer than notes is reported and left untouched", %{user: u, vault: v} do
      note = write!(u, v, "drift.md", "drift")
      newer = <<1>> <> :crypto.strong_rand_bytes(60)

      Repo.query!("UPDATE note_bodies SET content_ct = $2 WHERE note_id = $1", [
        Ecto.UUID.dump!(note.id),
        newer
      ])

      ref = make_ref()
      me = self()

      :telemetry.attach(
        "drift-#{inspect(ref)}",
        [:engram, :note_split, :body_drift],
        fn _, %{count: c}, _, _ -> if self() == me, do: send(me, {ref, c}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("drift-#{inspect(ref)}") end)

      assert :done = NoteSplit.run_pass()
      assert_received {^ref, 1}
      assert row(note.id)["b_content"] == newer
    end

    # The body join matches the owner as well as the note (R5), so a body
    # row whose user_id differs from its note's is invisible to every read.
    # The drift report must still see it (reported, never repaired). Read as
    # the fleet walk does: the maintenance pool has no tenant guard and its
    # policy admits every row, which the suite's superuser stands in for.
    defmodule FleetRepo do
      @moduledoc false
      def all(query), do: Engram.Repo.all(query, skip_tenant_check: true)
      def query!(sql, params), do: Engram.Repo.query!(sql, params)
    end

    test "a body row owned by another user is drift; a clean one is not", %{user: u, vault: v} do
      note = write!(u, v, "owner.md", "owner")
      clean = write!(u, v, "clean2.md", "clean")
      ids = [note.id, clean.id]
      assert NoteSplit.drift_ids(FleetRepo, ids) == []

      Repo.query!("UPDATE note_bodies SET user_id = $2 WHERE note_id = $1", [
        Ecto.UUID.dump!(note.id),
        Ecto.UUID.dump!(Ecto.UUID.generate())
      ])

      assert NoteSplit.drift_ids(FleetRepo, ids) == [note.id]
      assert row(note.id)["b_content"], "the body row must be left in place"
    end

    test "a clean table reports no drift", %{user: u, vault: v} do
      _ = write!(u, v, "clean.md", "clean")
      ref = make_ref()
      me = self()

      :telemetry.attach(
        "nodrift-#{inspect(ref)}",
        [:engram, :note_split, :body_drift],
        fn _, %{count: c}, _, _ -> if self() == me, do: send(me, {ref, c}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("nodrift-#{inspect(ref)}") end)

      assert :done = NoteSplit.run_pass()
      assert_received {^ref, 0}
    end

    # The daily re-verify of a closed ledger walked every notes window and
    # de-TOASTed both bodies of every note for the drift report: in prod ~95
    # windows a day, ~700 ms and 1.6-1.9k disk reads each. The derive and body
    # triggers fill every row for every writer of any release, so a closed
    # ledger stays closed: no pass, no read.
    test "a closed ledger's daily re-verify reads no notes or bodies", %{user: u, vault: v} do
      for i <- 1..3, do: write!(u, v, "r#{i}.md", "r#{i}")
      assert :done = NoteSplit.run_pass()
      :ok = DataMigrations.mark_done(NoteSplit.name(), NoteSplit.version())
      tables = ~w(notes note_bodies)
      before = TableReads.count(tables)

      assert DataMigrationsRunner.run(NoteSplit, true) == :skipped
      assert TableReads.count(tables) == before
    end

    # #2276: one row needing work at the END of the id order, behind clean
    # ones. Every statement reading `notes` is a keyset window or confined to
    # one window's ids: no "next N rows that need work", no EXISTS over the
    # table.
    test "a row at the end of the table, every statement one window", %{user: u, vault: v} do
      notes = for i <- 1..9, do: write!(u, v, "w#{i}.md", "w#{i}")
      last = Enum.max_by(notes, & &1.id)

      Repo.query!("UPDATE notes SET is_folder = NULL WHERE id = $1", [
        Ecto.UUID.dump!(last.id)
      ])

      {_, queries} =
        QueryRecorder.record(fn ->
          assert {:more, rows: 1} = NoteSplit.run_pass(batch: 2)
          assert :done = NoteSplit.run_pass(batch: 2)
        end)

      assert row(last.id)["is_folder"] == false
      assert Enum.any?(queries, &(&1.sql =~ "notes"))
      assert QueryRecorder.unwindowed(queries, "notes", 2) == []
    end

    test "keyset-pages across batches without rescanning", %{user: u, vault: v} do
      notes = for p <- ~w(p1.md p2.md p3.md), do: write!(u, v, p, p)

      for n <- notes do
        Repo.query!("UPDATE notes SET is_folder = NULL WHERE id = $1", [Ecto.UUID.dump!(n.id)])
      end

      # Batches of 2: a full batch, then a short one that ends the pass.
      assert {:more, rows: 3} = NoteSplit.run_pass(batch: 2)
      assert Enum.all?(notes, &(row(&1.id)["is_folder"] == false))
      assert :done = NoteSplit.run_pass(batch: 2)
    end
  end
end
