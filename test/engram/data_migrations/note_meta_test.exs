defmodule Engram.DataMigrations.NoteMetaTest do
  use Engram.DataCase, async: false

  setup {Engram.Fixtures, :mid_upgrade_shape}
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Engram.RlsCase

  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.DataMigrations.NoteMeta
  alias Engram.Fixtures
  alias Engram.Links
  alias Engram.Links.NoteLink
  alias Engram.Notes
  alias Engram.Notes.{Helpers, Note}
  alias Engram.Workers.{DataMigrationsRunner, RebuildStaleNote}

  # A `---foo` close: the old rules closed the frontmatter there, the shared
  # fence rule (#2564) does not, so title and tags read differently.
  @content "---\ntags: [old]\n---foo\n# Heading\n\nsee [[Other]] #inline\n"

  setup do
    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user, is_default: true)
    %{user: user, vault: vault}
  end

  defp derived(content, path \\ "n.md"), do: Helpers.extract_title_and_tags(content, path)

  defp upsert!(ctx, path, content) do
    {:ok, note} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => path, "content" => content},
        actor: "api"
      )

    Repo.delete_all(from(l in NoteLink, where: l.source_note_id == ^note.id),
      skip_tenant_check: true
    )

    note
  end

  # A note stored under older rules: its title and tags are not what the
  # current rules derive (written bound to the row, as a writer would), and
  # its links were never extracted.
  defp stale_note(ctx, path \\ "n.md") do
    note = upsert!(ctx, path, @content)
    {:ok, dek} = Crypto.get_dek(ctx.user)

    {title_ct, title_n} =
      Envelope.encrypt("old title", dek, Crypto.aad_for_row(:notes, :title, note.id))

    {tags_ct, tags_n} =
      Envelope.encrypt(
        :erlang.term_to_binary(["old"]),
        dek,
        Crypto.aad_for_row(:notes, :tags, note.id)
      )

    Fixtures.write_note_body!(note.id,
      title_ciphertext: title_ct,
      title_nonce: title_n,
      tags_ciphertext: tags_ct,
      tags_nonce: tags_n
    )

    note
  end

  # A note already right under the current rules (no links to extract).
  defp current_note(ctx, content), do: upsert!(ctx, "c.md", content)

  defp decrypted(note, user) do
    {:ok, n} = Crypto.maybe_decrypt_note_fields(Fixtures.raw_note!(note.id), user)
    n
  end

  defp links(note),
    do:
      Repo.all(from(l in NoteLink, where: l.source_note_id == ^note.id), skip_tenant_check: true)

  defp run_until_done(n \\ 5) do
    Enum.reduce_while(1..n, nil, fn _, _ ->
      case NoteMeta.run_pass(batch: 50) do
        :done -> {:halt, :done}
        more -> {:cont, more}
      end
    end)
  end

  test "a note stored under the old rules gets the current title, tags and links", ctx do
    note = stale_note(ctx)
    {title, tags} = derived(@content)
    # Precondition: the fixture really is stale, or the asserts below prove nothing.
    assert decrypted(note, ctx.user).title == "old title"
    assert title != "old title"
    assert links(note) == []

    assert {:more, rows: 1} = NoteMeta.run_pass(batch: 50)

    healed = decrypted(note, ctx.user)
    assert {healed.title, healed.tags} == {title, tags}
    assert healed.meta_version == Helpers.meta_version()
    assert [%NoteLink{}] = links(note)
    assert_enqueued(worker: RebuildStaleNote, args: %{note_id: note.id, key_aliases: true})

    # The next walk rewrites nothing and closes.
    assert :done = NoteMeta.run_pass(batch: 50)
  end

  test "an up-to-date note is stamped only: no rewrite, no re-embed", ctx do
    note = current_note(ctx, "---\ntags: [a]\n---\n# Fine\n\nbody #b\n")
    before = Fixtures.raw_note!(note.id)

    assert :done = run_until_done()

    after_ = Fixtures.raw_note!(note.id)
    assert after_.meta_version == Helpers.meta_version()

    for f <- [
          :title_ciphertext,
          :tags_ciphertext,
          :tags_hmac,
          :version,
          :seq,
          :updated_at,
          :embed_hash
        ],
        do: assert(Map.get(after_, f) == Map.get(before, f), "#{f} moved")

    refute_enqueued(worker: RebuildStaleNote)
  end

  # v2: `[[Gamma\|G]]`, the table-cell form of an aliased link, targets
  # Gamma (it stored `Gamma\`, dangling). A note checked under v1 must be
  # re-derived without anyone editing it.
  test "a note checked under v1 is re-derived and gains the table-alias edge", ctx do
    gamma = upsert!(ctx, "Gamma.md", "# Gamma\n")
    note = upsert!(ctx, "t.md", "| a | b |\n|---|---|\n| [[Gamma\\|G]] | x |\n")

    Repo.update_all(
      from(n in Note, where: n.id in ^[note.id, gamma.id]),
      [set: [meta_version: 1]],
      skip_tenant_check: true
    )

    assert :done = run_until_done()
    assert decrypted(note, ctx.user).meta_version == Helpers.meta_version()

    assert [%{target_text: "Gamma", alias: "G", target_path: "Gamma.md", dangling: false}] =
             Links.links_for_note(ctx.user, note.id)
  end

  # v3: the file cards of a canvas are links (Engram#3196). A board checked
  # under v2 has no row for them, so a rename would not find it.
  test "a board checked under v2 gains its file-card link; every other note is re-checked",
       ctx do
    file = upsert!(ctx, "Notes/T.md", "# T\n")
    card = %{"id" => "a", "type" => "file", "file" => "Notes/T.md", "subpath" => "#H"}
    place = %{"x" => 0, "y" => 0, "width" => 100, "height" => 100}
    json = Jason.encode!(%{"nodes" => [Map.merge(card, place)], "edges" => []})
    board = upsert!(ctx, "B.canvas", json)

    Repo.update_all(
      from(n in Note, where: n.id in ^[board.id, file.id]),
      [set: [meta_version: 2]],
      skip_tenant_check: true
    )

    assert :done = run_until_done()

    assert [%{target_text: "Notes/T.md", anchor: "H", target_path: "Notes/T.md", dangling: false}] =
             Links.links_for_note(ctx.user, board.id)

    # The walk is not limited to boards.
    current = Helpers.meta_version()
    assert Enum.map([board, file], &decrypted(&1, ctx.user).meta_version) == [current, current]
  end

  # v4: a property that is one link is a link (Engram#3231). A note checked
  # under v3 has no row for it, so a rename would not find it.
  test "a note checked under v3 gains its property link", ctx do
    assert Helpers.meta_version() == 4
    assert NoteMeta.name() == "note_meta:4"

    upsert!(ctx, "T.md", "# T\n")
    note = upsert!(ctx, "N.md", ~s(---\nup: "[[T#H]]"\n---\nbody\n))

    Repo.update_all(from(n in Note, where: n.id == ^note.id), [set: [meta_version: 3]],
      skip_tenant_check: true
    )

    assert :done = run_until_done()
    assert decrypted(note, ctx.user).meta_version == 4

    assert [%{target_text: "T", anchor: "H", target_path: "T.md", dangling: false}] =
             Links.links_for_note(ctx.user, note.id)
  end

  test "a note already stamped with the current rules is not read again", ctx do
    note = stale_note(ctx)

    Repo.update_all(
      from(n in Note, where: n.id == ^note.id),
      [set: [meta_version: Helpers.meta_version()]],
      skip_tenant_check: true
    )

    assert :done = NoteMeta.run_pass(batch: 50)
    assert decrypted(note, ctx.user).title == "old title"
    refute_enqueued(worker: RebuildStaleNote)
  end

  test "kill switch off (the default): the runner does no work", ctx do
    note = stale_note(ctx)
    refute NoteMeta.enabled?()

    assert :ok = perform_job(DataMigrationsRunner, %{})

    row = decrypted(note, ctx.user)
    assert row.title == "old title"
    assert is_nil(row.meta_version)
    assert links(note) == []
  end

  test "registered with the runner, off until the override turns it on" do
    assert NoteMeta in DataMigrationsRunner.migrations()
    refute NoteMeta.enabled?()
    Engram.ServiceConfig.put_override(:note_meta_backfill, true)
    assert NoteMeta.enabled?()
  end

  test "a pass is bounded: it stops after max_fixed rewrites and resumes", ctx do
    notes = for i <- 1..3, do: stale_note(ctx, "n#{i}.md")
    stamped = fn -> Enum.count(notes, &(decrypted(&1, ctx.user).meta_version != nil)) end

    assert {:more, rows: 1} = NoteMeta.run_pass(batch: 1, max_fixed: 1)
    assert stamped.() == 1
    assert {:more, rows: 1} = NoteMeta.run_pass(batch: 1, max_fixed: 1)
    assert stamped.() == 2
  end

  describe "a change between the read and the write" do
    # The read the pass makes, and the write it would make from it.
    defp read_and_derive(ctx, note) do
      {:ok, row, tail} = Engram.Notes.fetch_note_with_tail_for_worker(note.id, ctx.user.id)
      {:ok, dec} = Crypto.maybe_decrypt_note_fields(row, ctx.user)
      {dec, tail, derived(@content), Engram.Links.Parser.extract(@content)}
    end

    test "a note trashed in between is left: not stamped, not rewritten", ctx do
      note = stale_note(ctx)
      {dec, tail, meta, parsed} = read_and_derive(ctx, note)

      Repo.update_all(
        from(n in Note, where: n.id == ^note.id),
        [set: [deleted_at: DateTime.utc_now()]],
        skip_tenant_check: true
      )

      assert :left = NoteMeta.write(ctx.user, dec, tail, meta, parsed)
      row = decrypted(note, ctx.user)
      assert row.title == "old title"
      assert is_nil(row.meta_version)
      assert links(note) == []
      refute_enqueued(worker: RebuildStaleNote)
    end

    test "a tail write in between (an unsaved CRDT edit) leaves the note", ctx do
      note = stale_note(ctx)
      {dec, tail, meta, parsed} = read_and_derive(ctx, note)

      Repo.insert!(
        %Engram.Notes.CrdtUpdateLog{
          note_id: note.id,
          user_id: ctx.user.id,
          vault_id: ctx.vault.id,
          update_ciphertext: <<1, 2, 3>>,
          update_nonce: <<0::96>>
        },
        skip_tenant_check: true
      )

      assert :left = NoteMeta.write(ctx.user, dec, tail, meta, parsed)
      assert links(note) == []
      assert is_nil(decrypted(note, ctx.user).meta_version)
    end

    test "a moved title's re-index is queued in the same transaction as the stamp", ctx do
      note = stale_note(ctx)
      {dec, tail, meta, parsed} = read_and_derive(ctx, note)

      # The insert fails: the stamp and title must roll back with it, or the
      # stamped note would never be revisited and never re-indexed.
      Repo.query!(
        "ALTER TABLE oban_jobs ADD CONSTRAINT nm_refuse CHECK (worker <> 'Engram.Workers.RebuildStaleNote')"
      )

      assert_raise Ecto.ConstraintError, fn ->
        NoteMeta.write(ctx.user, dec, tail, meta, parsed)
      end

      row = decrypted(note, ctx.user)
      assert row.title == "old title"
      assert is_nil(row.meta_version)
    end
  end

  # A rebind hands a note over (NULL stamp + reopen) while a pass is mid-walk
  # and already past that note's id. The pass must not save its cursor or
  # close the ledger clean over the reopen, or the note is never re-derived.
  test "a reopen during a pass is not lost: the note still heals", ctx do
    [first, second] = for p <- ["a1.md", "a2.md"], do: stale_note(ctx, p)
    [x, _] = Enum.sort_by([first, second], & &1.id)
    # Both already checked: the walk would end clean.
    Repo.update_all(
      from(n in Note, where: n.id in ^[first.id, second.id]),
      [set: [meta_version: Helpers.meta_version()]],
      skip_tenant_check: true
    )

    {:ok, calls} = Agent.start_link(fn -> 0 end)

    step = fn ids, wctx ->
      result = NoteMeta.heal_window(ids, wctx)

      # After the first window (x, already passed): x is handed back.
      if Agent.get_and_update(calls, &{&1, &1 + 1}) == 0 do
        Repo.update_all(from(n in Note, where: n.id == ^x.id), [set: [meta_version: nil]],
          skip_tenant_check: true
        )

        :ok = Engram.DataMigrations.reopen(NoteMeta.name(), NoteMeta.version())
      end

      result
    end

    refute Engram.Backfill.IdWindows.heal_pass(NoteMeta.name(), Note, step,
             batch_size: 1,
             fun_in_tenant: false
           ) == :done

    assert :done = run_until_done()
    assert decrypted(x, ctx.user).title == elem(derived(@content), 0)
  end

  # A row lock held past the app pool's lock_timeout (55P03) on one note must
  # leave that note for a later pass, not abort the pass and lose its cursor.
  test "a lock timeout on one note leaves it and the pass goes on", ctx do
    held = stale_note(ctx, "held.md")
    other = stale_note(ctx, "other.md")

    Repo.query!("""
    CREATE FUNCTION nm_lock_timeout() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.id = '#{held.id}' THEN
        RAISE EXCEPTION 'canceling statement due to lock timeout' USING ERRCODE = '55P03';
      END IF;
      RETURN NEW;
    END $$
    """)

    Repo.query!(
      "CREATE TRIGGER nm_lock_timeout BEFORE UPDATE OF meta_version ON notes FOR EACH ROW EXECUTE FUNCTION nm_lock_timeout()"
    )

    assert {:more, _} = NoteMeta.run_pass(batch: 50)
    assert is_nil(decrypted(held, ctx.user).meta_version)
    assert decrypted(other, ctx.user).meta_version == Helpers.meta_version()
  end

  describe "tenant scoping" do
    test "control: in another tenant's context the heal reads and writes nothing", ctx do
      note = stale_note(ctx)
      other = insert(:user)

      assert {0, false} =
               as_prod_role_committing(fn ->
                 NoteMeta.heal_window([note.id], %{repo: Repo, user_id: other.id})
               end)

      row = decrypted(note, ctx.user)
      assert row.title == "old title"
      assert is_nil(row.meta_version)
    end

    test "in the owner's tenant the heal rewrites the row", ctx do
      note = stale_note(ctx)

      assert {1, false} =
               as_prod_role_committing(fn ->
                 NoteMeta.heal_window([note.id], %{repo: Repo, user_id: ctx.user.id})
               end)

      assert decrypted(note, ctx.user).title == elem(derived(@content), 0)
    end
  end

  test "a rotation that starts after the check refuses the heal", ctx do
    note = stale_note(ctx)
    locked? = Engram.RotationRace.lock_after_check(ctx.user)

    assert NoteMeta.run_pass(batch: 50) != :done
    assert locked?.()
    assert decrypted(note, ctx.user).title == "old title"
    assert links(note) == []
  end
end
