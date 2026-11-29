defmodule Engram.Notes.KeylessNoteWritesTest do
  # Release M is release N's rollback target: every write path M runs must
  # handle a live note with no stored path (`Engram.KeylessNotes`), under
  # prod's shape CHECK (release L's v5: a keyless note may only be live, so a
  # tombstone must carry its path).
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox

  alias Engram.{Crypto, KeylessNotes, Notes, Repo}
  alias Engram.Crypto.UserDekRotation
  alias Engram.Notes.Name
  alias Engram.Workers.EmbedNote

  setup :verify_on_exit!

  setup do
    :ok = KeylessNotes.install_shape!()

    bypass = Bypass.open()
    Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

    Bypass.stub(bypass, :any, :any, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        ~s({"result": {"points": [], "next_page_offset": null}, "status": "ok"})
      )
    end)

    # The keyword refresh paces on the collection's health.
    Engram.QdrantStub.stub_healthy(bypass)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    # A real vault row (its name decrypts): the DEK rotation test rewraps it.
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Keyless", Ecto.UUID.generate())

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "A/B/x.md", "content" => "# X\n\nbody"},
        actor: "api"
      )

    :ok = KeylessNotes.keyless!(note.id)
    %{user: user, vault: vault, note: note}
  end

  defp tombstone(id) do
    %{rows: [[deleted_at, hmac]]} =
      Repo.query!("SELECT deleted_at, path_hmac FROM notes WHERE id = $1", [Ecto.UUID.dump!(id)])

    {deleted_at, hmac}
  end

  defp tombstoned_at!(user, id, path) do
    {:ok, fk} = Crypto.dek_filter_key(user)
    {deleted_at, hmac} = tombstone(id)
    assert deleted_at
    assert hmac == Crypto.hmac_field(fk, path)
  end

  describe "delete" do
    test "a single delete tombstones it at its shown path", %{user: u, vault: v, note: n} do
      assert :deleted = Notes.delete_note_reporting(u, v, "A/B/x.md")
      tombstoned_at!(u, n.id, "A/B/x.md")
    end

    test "a batch delete tombstones it at its shown path", %{user: u, vault: v, note: n} do
      assert {:ok, %{deleted: 1}} = Notes.batch_delete_notes(u, v, [n.id])
      tombstoned_at!(u, n.id, "A/B/x.md")
    end

    test "a folder delete tombstones it at its shown path", %{user: u, vault: v, note: n} do
      assert {:ok, _} = Notes.delete_folder(u, v, "A")
      tombstoned_at!(u, n.id, "A/B/x.md")
    end
  end

  test "an embed pass indexes it at its derived path", %{note: n} do
    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
    end)

    assert :ok = perform_job(EmbedNote, %{note_id: n.id})
    assert Engram.Fixtures.raw_note!(n.id).embed_hash
  end

  test "the search id join finds it by its derived path", %{user: u, vault: v, note: n} do
    assert Notes.note_ids_for_paths(u, v, ["A/B/x.md", "A/B/none.md"]) == %{"A/B/x.md" => n.id}
  end

  # Its name is its only address: a rotation must rewrap it and re-key its
  # name hashes under the new filter key, stamped on the new name nonce.
  test "a DEK rotation rewraps and re-keys its name", %{user: u, vault: v, note: n} do
    assert :ok = UserDekRotation.rotate_user(u.id)
    u = Engram.Accounts.get_user_uncached(u.id)
    {:ok, dek} = Crypto.get_dek(u)
    {:ok, fk} = Crypto.dek_filter_key(u)

    %{rows: [[ct, nonce, hmac, ci, stamp]]} =
      Repo.query!(
        "SELECT name_ciphertext, name_nonce, name_hmac, name_ci_hmac, name_stamp " <>
          "FROM notes WHERE id = $1",
        [Ecto.UUID.dump!(n.id)]
      )

    assert {:ok, "x.md"} = Name.decrypt(:notes, dek, n.id, ct, nonce)
    assert hmac == Name.hmac(fk, "x.md")
    assert ci == Name.ci_hmac(fk, "x.md")
    assert stamp == Engram.Crypto.NameKeys.stamp(nonce)
    assert {:ok, %{id: id}} = Notes.get_note(u, v, "A/B/x.md")
    assert id == n.id

    # Its link-target key follows the new filter key too.
    %{rows: [[basename]]} =
      Repo.query!("SELECT basename_hmac FROM notes WHERE id = $1", [Ecto.UUID.dump!(n.id)])

    assert basename == Crypto.hmac_field(fk, Engram.Links.basename_key("x.md"))
  end

  # The post-flip fingerprint remap reads the note's path to re-chunk it.
  test "a DEK rotation remaps its chunk fingerprints without failing", %{user: u, note: n} do
    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
    end)

    assert :ok = perform_job(EmbedNote, %{note_id: n.id})

    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = UserDekRotation.rotate_user(u.id) end)
    refute log =~ "post-flip fingerprint remap failed"
  end

  test "a client ctime is set on it by its derived path", %{user: u, vault: v, note: n} do
    assert {:ok, 1} = Notes.set_client_ctimes(u, v, [%{path: "A/B/x.md", ctime: 1_700_000_000}])

    %{rows: [[at]]} =
      Repo.query!("SELECT ctime_at FROM notes WHERE id = $1", [Ecto.UUID.dump!(n.id)])

    assert at
  end

  # Its search name terms come from its name: the self-heal (drain, backfill,
  # DEK rotation's resync) reads a stale note's filename from the path it
  # does not have.
  test "the name-terms self-heal writes its terms from its name", %{user: u, note: n} do
    id = Ecto.UUID.dump!(n.id)
    Repo.query!("UPDATE notes SET name_terms_stamp = NULL WHERE id = $1", [id])
    Repo.query!("DELETE FROM name_terms WHERE ref_id = $1", [id])

    assert Engram.Search.NameTerms.heal_user(Engram.Notes.Note, u.id) == 1
    {:ok, fk} = Crypto.dek_filter_key(u)

    %{rows: dims} = Repo.query!("SELECT dim FROM name_terms WHERE ref_id = $1", [id])
    expected = Engram.Search.NameTerms.dims(["X", "x"], fk)
    assert dims |> List.flatten() |> Enum.sort() == Enum.sort(Enum.uniq(expected))

    %{rows: [[stamp]]} =
      Repo.query!("SELECT name_terms_stamp FROM notes WHERE id = $1", [id])

    refute binary_part(stamp, 0, 1) == <<0>>
  end

  # A resurrect (a CRDT create of a tombstoned id) onto a taken path gets the
  # reply a keyed holder gets (#2724's fence, #2722's reply), and the holder
  # is untouched.
  test "a resurrect onto its path is refused as onto a keyed holder", %{
    user: u,
    vault: v,
    note: n
  } do
    {:ok, other} =
      Notes.upsert_note(u, v, %{"path" => "K/y.md", "content" => "k"}, actor: "api")

    refused =
      for path <- ["A/B/x.md", "K/y.md"] do
        {:ok, dead} =
          Notes.upsert_note(u, v, %{"path" => "T/#{path}", "content" => "t"}, actor: "api")

        :ok = Notes.delete_note(u, v, "T/#{path}")
        Notes.genesis_crdt_note(u, v, dead.id, path) |> Tuple.delete_at(2)
      end

    assert refused == [{:error, :path_taken}, {:error, :path_taken}]
    assert {:ok, %{id: id}} = Notes.get_note(u, v, "A/B/x.md")
    assert id == n.id
    assert {:ok, %{id: kept}} = Notes.get_note(u, v, "K/y.md")
    assert kept == other.id
  end

  test "a delete by id tombstones it at its derived path", %{user: u, vault: v, note: n} do
    assert :ok = Notes.delete_note_by_id(u, v, n.id)
    tombstoned_at!(u, n.id, "A/B/x.md")
  end

  test "a keyword refresh resparses it", %{user: u, note: n} do
    assert :ok =
             perform_job(Engram.Workers.RefreshKeywordVectors, %{note_id: n.id, user_id: u.id})
  end

  test "the vault name index lists it at its derived path", %{user: u, vault: v} do
    Engram.Notes.NameIndex.clear()
    assert {:ok, paths, _total} = Engram.Notes.NameIndex.search(u, v, "x", 10)
    assert "A/B/x.md" in paths
  end

  describe "links" do
    setup %{user: u, vault: v} do
      {:ok, source} =
        Notes.upsert_note(u, v, %{"path" => "S/s.md", "content" => "see [[x]]"}, actor: "api")

      assert :ok =
               perform_job(Engram.Workers.ExtractNoteLinks, %{note_id: source.id, user_id: u.id})

      %{source: source}
    end

    test "a link resolves to it, with its derived path", %{user: u, vault: v, note: n, source: s} do
      assert {:note, id} = Engram.Links.resolve_target(u, v, "x", "wikilink")
      assert id == n.id
      assert [%{target_path: "A/B/x.md"}] = Engram.Links.links_for_note(u, s.id)
      assert [%{source_path: "S/s.md"}] = Engram.Links.backlinks_for_note(u, n.id)
    end

    # Prod's id form (`note_split` done): the stale part returns it (its
    # NULL `link_keys_v` reads stale); no keyless part is sent.
    test "with the id keys, a link still resolves to it", %{user: u, vault: v, note: n} do
      :ok = Engram.DataMigrations.mark_done("note_split", 1)
      Engram.Cache.clear_local(:note_split)
      on_exit(fn -> Engram.Cache.clear_local(:note_split) end)
      assert Notes.Keys.ids?()
      assert {:note, id} = Engram.Links.resolve_target(u, v, "x", "wikilink")
      assert id == n.id
    end

    test "a keyless source shows its derived path in backlinks", %{user: u, vault: v, source: s} do
      {:ok, target} =
        Notes.upsert_note(u, v, %{"path" => "x2.md", "content" => "t"}, actor: "api")

      {:ok, s2} =
        Notes.upsert_note(u, v, %{"path" => "S/s2.md", "content" => "see [[x2]]"}, actor: "api")

      assert :ok = perform_job(Engram.Workers.ExtractNoteLinks, %{note_id: s2.id, user_id: u.id})
      :ok = KeylessNotes.keyless!(s2.id)
      _ = s
      assert [%{source_path: "S/s2.md"}] = Engram.Links.backlinks_for_note(u, target.id)
    end
  end

  # Review of 354f19978, HIGH 1: another live row holds the key of the
  # keyless note's shown path (a stale or drift key). Keying the live row
  # first collided on `notes_path_live`; the tombstone writes the key in the
  # same statement, outside that unique index.
  describe "delete with the shown path's key held by another row" do
    setup %{user: u, vault: v} do
      {:ok, holder} =
        Notes.upsert_note(u, v, %{"path" => "Q/p.md", "content" => "p"}, actor: "api")

      {:ok, fk} = Crypto.dek_filter_key(u)

      Repo.query!("UPDATE notes SET path_hmac = $2 WHERE id = $1", [
        Ecto.UUID.dump!(holder.id),
        Crypto.hmac_field(fk, "A/B/x.md")
      ])

      %{holder: holder}
    end

    test "a batch delete tombstones it", %{user: u, vault: v, note: n, holder: h} do
      assert {:ok, %{deleted: 1}} = Notes.batch_delete_notes(u, v, [n.id])
      tombstoned_at!(u, n.id, "A/B/x.md")
      assert {nil, _} = tombstone(h.id)
    end

    test "a folder delete tombstones it", %{user: u, vault: v, note: n, holder: h} do
      assert {:ok, _} = Notes.delete_folder(u, v, "A")
      tombstoned_at!(u, n.id, "A/B/x.md")
      assert {nil, _} = tombstone(h.id)
    end

    # Review of eeecf151e: a delete by id re-resolved the path, and the drift
    # holder of its key was the note deleted.
    test "a delete by id tombstones it, never the holder", %{
      user: u,
      vault: v,
      note: n,
      holder: h
    } do
      assert :ok = Notes.delete_note_by_id(u, v, n.id)
      tombstoned_at!(u, n.id, "A/B/x.md")
      assert {nil, _} = tombstone(h.id)
    end
  end

  # The holder is a STALE key (its own folder moved without a cascade), which
  # a lookup skips (`Location.here/0`), so a single delete by path finds the
  # keyless note; keying it live collided with the holder (23505).
  describe "single delete with a stale key holding its shown path" do
    setup %{user: u, vault: v} do
      {:ok, holder} =
        Notes.upsert_note(u, v, %{"path" => "Q/p.md", "content" => "p"}, actor: "api")

      {:ok, fk} = Crypto.dek_filter_key(u)
      q = Repo.with_tenant!(u.id, fn -> Engram.Folders.Rows.ids_by_path(u, v.id, ["Q"]) end)["Q"]
      Repo.query!("UPDATE folders SET notes_cascaded = false WHERE id = $1", [Ecto.UUID.dump!(q)])

      Repo.query!("UPDATE notes SET path_hmac = $2 WHERE id = $1", [
        Ecto.UUID.dump!(holder.id),
        Crypto.hmac_field(fk, "A/B/x.md")
      ])

      %{holder: holder}
    end

    test "it is tombstoned, the holder untouched", %{user: u, vault: v, note: n, holder: h} do
      assert :deleted = Notes.delete_note_reporting(u, v, "A/B/x.md")
      tombstoned_at!(u, n.id, "A/B/x.md")
      assert {nil, _} = tombstone(h.id)
    end
  end

  # Review of eeecf151e: with a dead ancestor it has no shown path, so every
  # listing of the vault fails (kept); it must still be removable. Its
  # tombstone records its name under the root (outside the live unique
  # index), logged at error.
  describe "a broken chain" do
    setup %{user: u, vault: v} do
      a = Repo.with_tenant!(u.id, fn -> Engram.Folders.Rows.ids_by_path(u, v.id, ["A"]) end)["A"]
      Repo.query!("UPDATE folders SET deleted_at = now() WHERE id = $1", [Ecto.UUID.dump!(a)])
      :ok
    end

    # The plugin applies a catch-up delete by PATH: a tombstone at the bare
    # name would trash an unrelated root note of that name on every device
    # catching up (review of dce319e34). The id makes the path unholdable.
    test "a delete by id tombstones it at its name with its id; a root namesake lives",
         %{user: u, vault: v, note: n} do
      {:ok, root} = Notes.upsert_note(u, v, %{"path" => "x.md", "content" => "r"}, actor: "api")

      log =
        ExUnit.CaptureLog.capture_log(fn -> assert :ok = Notes.delete_note_by_id(u, v, n.id) end)

      tombstoned_at!(u, n.id, "x (#{n.id}).md")
      assert log =~ "location keyless chain broken"

      assert {:ok, %{id: id}} = Notes.get_note(u, v, "x.md")
      assert id == root.id

      {:ok, %{changes: changes}} = Notes.list_changes_by_seq(u, v, root.seq)
      assert %{path: path} = Enum.find(changes, &(&1.id == n.id))
      assert path == "x (#{n.id}).md"
      refute Enum.any?(changes, &(&1.path == "x.md" and &1.id != root.id))
    end

    test "a batch delete tombstones it at its name with its id", %{user: u, vault: v, note: n} do
      assert {:ok, %{deleted: 1}} = Notes.batch_delete_notes(u, v, [n.id])
      tombstoned_at!(u, n.id, "x (#{n.id}).md")
    end
  end

  # HIGH 3: the meta backfill re-derives title and tags from the path.
  # A note with no title line takes its title from its filename.
  test "the note-meta backfill heals it", %{user: u, vault: v} do
    {:ok, n} =
      Notes.upsert_note(u, v, %{"path" => "A/B/plain.md", "content" => "no title"}, actor: "api")

    :ok = KeylessNotes.keyless!(n.id)
    Repo.query!("UPDATE notes SET meta_version = NULL WHERE id = $1", [Ecto.UUID.dump!(n.id)])

    assert {_, false} =
             Engram.DataMigrations.NoteMeta.heal_window([n.id], %{repo: Repo, user_id: u.id})

    %{rows: [[mv]]} =
      Repo.query!("SELECT meta_version FROM notes WHERE id = $1", [Ecto.UUID.dump!(n.id)])

    assert mv
  end

  # LOW: a refused write's 409 body names the note where it is shown.
  test "a stale-base refusal serves it at its derived path", %{user: u, vault: v} do
    assert {:error, :version_conflict, %{path: "A/B/x.md"}} =
             Notes.upsert_note(
               u,
               v,
               %{"path" => "A/B/x.md", "content" => "new", "base_hash" => "stale"},
               actor: "api"
             )
  end
end
