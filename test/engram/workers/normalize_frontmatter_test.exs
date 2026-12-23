defmodule Engram.Workers.NormalizeFrontmatterTest do
  @moduledoc """
  #3065: the off-peak pass rewrites stored frontmatter into the canonical
  form through the CRDT checkpoint, stamps the embed hashes forward and
  queues no embed; it is idempotent, resumes a crashed page from its cursor,
  keeps the replaced text in history, leaves a note alone when only its stored
  body holds some text, and skips notes being edited.

  async: false: the window and batch are application env.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import ExUnit.CaptureLog

  alias Engram.Crypto
  alias Engram.Notes
  alias Engram.Notes.{BodyDrift, CrdtCheckpoint, CrdtRegistry, CrdtUpdateLog}
  alias Engram.Notes.{Frontmatter, NoteBody, Revisions}
  alias Engram.ServiceConfig
  alias Engram.Workers.NormalizeFrontmatter

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Normalize", Ecto.UUID.generate())

    Application.put_env(:engram, :frontmatter_normalize_window, {0, 24 * 60})

    on_exit(fn ->
      Application.delete_env(:engram, :frontmatter_normalize_window)
      Application.delete_env(:engram, :frontmatter_normalize_batch)
      Application.delete_env(:engram, :frontmatter_normalize_hop_ms)
      Application.delete_env(:engram, :drifted_body_copy_fun)
    end)

    %{user: user, vault: vault}
  end

  defp note(user, vault, path, content) do
    {:ok, note} = Notes.upsert_note(user, vault, %{path: path, content: content}, actor: "api")
    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
    CrdtRegistry.terminate_room(note.id)
    note
  end

  # A note written before #2579/#3074: `stored` sealed into content_ct with
  # its own hash, fully embedded at that hash, last edited an hour ago.
  defp old_format!(user, note_id, stored, opts \\ []) do
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: stored}, user, note_id)
    {:ok, key} = Crypto.dek_content_hash_key(user)
    hash = Crypto.hmac_content_hash(key, stored)
    ago = DateTime.add(DateTime.utc_now(), -Keyword.get(opts, :age_s, 3600), :second)

    Engram.Fixtures.write_note_body!(note_id,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce,
      content_hash: hash,
      embed_hash: Keyword.get(opts, :embed_hash, hash),
      dense_indexed_hash: hash,
      updated_at: ago
    )

    hash
  end

  defp row(user, note_id) do
    note = Repo.with_tenant!(user.id, fn -> NoteBody.get(note_id) end)
    {:ok, plain} = Crypto.decrypt_note_fields_stored(note, user)
    %{note | content: plain.content}
  end

  defp hash_of(user, text) do
    {:ok, key} = Crypto.dek_content_hash_key(user)
    Crypto.hmac_content_hash(key, text)
  end

  defp clear_jobs, do: Repo.delete_all(Oban.Job)

  defp enqueued_workers, do: all_enqueued() |> Enum.map(& &1.worker) |> Enum.uniq()

  defp props(text) do
    {block, _} = Frontmatter.split(text)
    {:ok, map} = YamlElixir.read_from_string(block)
    map
  end

  defp on!, do: ServiceConfig.put_override(:frontmatter_normalize, true)

  @canonical "---\ntitle: Hi\ntags:\n  - a\n  - b\n---\nbody text\n"
  @old "---\ntitle: Hi\ntags: [a, b]\ntitle: Hi\n---\nbody text\n"

  test "off by default: the job snoozes before any read", %{user: user, vault: vault} do
    refute NormalizeFrontmatter.enabled?()
    n = note(user, vault, "A/Off.md", @canonical)
    old_hash = old_format!(user, n.id, @old)

    assert {:snooze, _} = perform_job(NormalizeFrontmatter, %{"user_id" => user.id})
    assert row(user, n.id).content_hash == old_hash
  end

  test "an old-format note becomes canonical with 0 embed jobs, hashes stamped",
       %{user: user, vault: vault} do
    on!()
    n = note(user, vault, "A/Old.md", @canonical)
    assert row(user, n.id).content == @canonical
    old_format!(user, n.id, @old)
    before = row(user, n.id)
    clear_jobs()

    log =
      capture_log(fn ->
        assert :ok = perform_job(NormalizeFrontmatter, %{"user_id" => user.id})
      end)

    after_row = row(user, n.id)
    assert after_row.content == @canonical
    assert after_row.content_hash == hash_of(user, @canonical)
    assert after_row.embed_hash == after_row.content_hash
    assert after_row.dense_indexed_hash == after_row.content_hash
    assert after_row.version == before.version + 1
    assert after_row.seq > before.seq
    # Nobody edited it: it keeps its place in the recent lists.
    assert after_row.updated_at == before.updated_at

    # No embed, dense, link or dispatcher job: only the chain's next page.
    assert enqueued_workers() == ["Engram.Workers.NormalizeFrontmatter"]
    assert [%{args: %{"after_id" => last}}] = all_enqueued(worker: NormalizeFrontmatter)
    assert last == n.id

    refute log =~ "body text"
    refute log =~ "Old.md"
    refute log =~ n.id
  end

  test "idempotent: a second run writes nothing", %{user: user, vault: vault} do
    on!()
    n = note(user, vault, "A/Twice.md", @canonical)
    old_format!(user, n.id, @old)

    assert NormalizeFrontmatter.normalize_note(user, vault, n.id) == :normalized
    once = row(user, n.id)
    clear_jobs()

    assert NormalizeFrontmatter.normalize_note(user, vault, n.id) == :match
    assert :ok = perform_job(NormalizeFrontmatter, %{"user_id" => user.id})

    twice = row(user, n.id)
    assert twice.version == once.version
    assert twice.content_hash == once.content_hash
    assert enqueued_workers() == ["Engram.Workers.NormalizeFrontmatter"]
  end

  test "a key written twice alike is written once", %{user: user, vault: vault} do
    on!()
    n = note(user, vault, "A/Dup.md", "---\nstatus: draft\n---\nbody\n")
    old_format!(user, n.id, "---\nstatus: draft\nstatus: draft\n---\nbody\n")

    assert NormalizeFrontmatter.normalize_note(user, vault, n.id) == :normalized
    assert row(user, n.id).content == "---\nstatus: draft\n---\nbody\n"
  end

  # Text only the stored body holds: the pass must not pick a side.
  for {label, block} <- [
        second_value: "status: draft\nstatus: done\n",
        comment: "# mine\nstatus: draft\n",
        number_text: "version: 1.10\n"
      ] do
    test "stored text the canonical form lacks stays: #{label}", %{user: user, vault: vault} do
      on!()
      stored = "---\n#{unquote(block)}---\nbody\n"
      n = note(user, vault, "A/#{unquote(label)}.md", stored)
      hash = old_format!(user, n.id, stored)

      assert NormalizeFrontmatter.normalize_note(user, vault, n.id) == :not_format_only
      assert row(user, n.id).content == stored
      assert row(user, n.id).content_hash == hash
    end
  end

  test "the replaced text is kept in version history", %{user: user, vault: vault} do
    on!()
    n = note(user, vault, "A/Kept.md", @canonical)
    old_hash = old_format!(user, n.id, @old)

    assert NormalizeFrontmatter.normalize_note(user, vault, n.id) == :normalized

    {:ok, key} = Crypto.dek_content_hash_key(user)
    assert Revisions.drift_copy_reads?(user, n.id, old_hash, key)
  end

  test "no history copy, no write", %{user: user, vault: vault} do
    on!()
    n = note(user, vault, "A/NoCopy.md", @canonical)
    old_hash = old_format!(user, n.id, @old)
    before = row(user, n.id)
    Application.put_env(:engram, :drifted_body_copy_fun, fn _note, _hash -> :failed end)

    log =
      capture_log(fn ->
        send(self(), {:outcome, NormalizeFrontmatter.normalize_note(user, vault, n.id)})
      end)

    assert_received {:outcome, outcome}
    assert outcome in [:stale, :skipped]
    refute log =~ "FunctionClauseError"
    after_row = row(user, n.id)
    assert after_row.content_hash == old_hash
    assert after_row.version == before.version
  end

  test "a crash mid-page resumes from the same cursor", %{user: user, vault: vault} do
    on!()
    Application.put_env(:engram, :frontmatter_normalize_batch, 10)

    ids =
      for i <- 1..3 do
        n = note(user, vault, "C/N#{i}.md", @canonical)
        old_format!(user, n.id, @old)
        n.id
      end
      |> Enum.sort()

    # The crashed attempt wrote the page's first note and died before it
    # queued the next page; Oban retries the job with the same args.
    [first | _] = ids
    assert NormalizeFrontmatter.normalize_note(user, vault, first) == :normalized
    first_version = row(user, first).version
    clear_jobs()

    assert :ok = perform_job(NormalizeFrontmatter, %{"user_id" => user.id})

    for id <- ids do
      r = row(user, id)
      assert r.content == @canonical
      assert r.embed_hash == r.content_hash
    end

    # Written once, not twice.
    assert row(user, first).version == first_version
    assert [%{args: %{"after_id" => last}}] = all_enqueued(worker: NormalizeFrontmatter)
    assert last == List.last(ids)
    assert enqueued_workers() == ["Engram.Workers.NormalizeFrontmatter"]
  end

  test "skips notes being edited or not yet indexed", %{user: user, vault: vault} do
    on!()
    recent = note(user, vault, "D/Recent.md", @canonical)
    recent_hash = old_format!(user, recent.id, @old, age_s: 5)
    pending = note(user, vault, "D/Pending.md", @canonical)
    pending_hash = old_format!(user, pending.id, @old, embed_hash: "behind")

    assert :ok = perform_job(NormalizeFrontmatter, %{"user_id" => user.id})

    assert row(user, recent.id).content_hash == recent_hash
    assert row(user, pending.id).content_hash == pending_hash
  end

  test "skips a note with an open room or edits not yet saved", %{user: user, vault: vault} do
    on!()
    open = note(user, vault, "D/Open.md", @canonical)
    open_hash = old_format!(user, open.id, @old)
    unsaved = note(user, vault, "D/Unsaved.md", @canonical)
    unsaved_hash = old_format!(user, unsaved.id, @old)

    Repo.with_tenant!(user.id, fn ->
      Repo.insert!(%CrdtUpdateLog{
        note_id: unsaved.id,
        user_id: user.id,
        vault_id: vault.id,
        update_ciphertext: <<0>>,
        update_nonce: <<0>>
      })
    end)

    room = {:crdt_doc, open.id}
    :yes = :global.register_name(room, self())
    result = perform_job(NormalizeFrontmatter, %{"user_id" => user.id})
    :global.unregister_name(room)

    assert result == :ok
    assert row(user, open.id).content_hash == open_hash
    assert row(user, unsaved.id).content_hash == unsaved_hash
  end

  test "a retried page does not fork the chain", %{user: user, vault: vault} do
    on!()
    note(user, vault, "D/Chain.md", @canonical)
    clear_jobs()

    # The first attempt queued the next page and died before it was acked.
    assert :ok = perform_job(NormalizeFrontmatter, %{"user_id" => user.id})
    assert :ok = perform_job(NormalizeFrontmatter, %{"user_id" => user.id})
    assert [_one] = all_enqueued(worker: NormalizeFrontmatter)
  end

  test "a start while a page runs joins that chain instead of ending it",
       %{user: user, vault: vault} do
    on!()
    note(user, vault, "D/Running.md", @canonical)
    clear_jobs()

    # The fleet-wide chain's page is running: its next page is not queued yet.
    {:ok, page} = NormalizeFrontmatter.start()
    Repo.update_all(Oban.Job, set: [state: "executing"])

    assert {:ok, %{conflict?: true, id: id}} = NormalizeFrontmatter.start(user_id: user.id)
    assert id == page.id

    # So the running page can queue its own next page, still fleet-wide.
    assert :ok = perform_job(NormalizeFrontmatter, page.args)
    assert [%{args: args}] = all_enqueued(worker: NormalizeFrontmatter)
    refute Map.has_key?(args, "user_id")
  end

  test "a page out of time stops, and the next goes on from its last note",
       %{user: user, vault: vault} do
    on!()
    Application.put_env(:engram, :frontmatter_normalize_hop_ms, 0)
    ids = for i <- 1..2, do: note(user, vault, "D/Slow#{i}.md", @canonical).id
    for id <- ids, do: old_format!(user, id, @old)
    [first, second] = Enum.sort(ids)
    clear_jobs()

    assert :ok = perform_job(NormalizeFrontmatter, %{"user_id" => user.id})
    assert row(user, first).content == @canonical
    assert row(user, second).content == @old
    assert [%{args: %{"after_id" => ^first} = args}] = all_enqueued(worker: NormalizeFrontmatter)

    assert :ok = perform_job(NormalizeFrontmatter, args)
    assert row(user, second).content == @canonical
  end

  test "the flag going off mid-page stops it, and the next page goes on from there",
       %{user: user, vault: vault} do
    on!()
    ids = for i <- 1..2, do: note(user, vault, "D/Off#{i}.md", @canonical).id
    for id <- ids, do: old_format!(user, id, @old)
    [first, second] = Enum.sort(ids)
    clear_jobs()

    # Switched off while the first note is being written.
    Application.put_env(:engram, :drifted_body_copy_fun, fn note, hash ->
      ServiceConfig.put_override(:frontmatter_normalize, false)
      Revisions.keep_drifted(note, hash)
    end)

    assert :ok = perform_job(NormalizeFrontmatter, %{"user_id" => user.id})
    assert row(user, first).content == @canonical
    assert row(user, second).content == @old
    assert [%{args: %{"after_id" => ^first}}] = all_enqueued(worker: NormalizeFrontmatter)
  end

  test "a format-only write is refused once the row or the doc moved",
       %{user: user, vault: vault} do
    n = note(user, vault, "D/Moved.md", @canonical)
    old_hash = old_format!(user, n.id, @old)
    before = row(user, n.id)
    {:ok, state} = Crypto.decrypt_crdt_state(before, user)

    for pair <- [{"another", hash_of(user, @canonical)}, {old_hash, "another"}] do
      assert :skipped =
               CrdtCheckpoint.checkpoint_pruning(user.id, vault.id, n.id, state,
                 captured_version: before.version,
                 format_only: pair
               )
    end

    after_row = row(user, n.id)
    assert after_row.content == @old
    assert after_row.version == before.version
    assert after_row.embed_hash == old_hash
  end

  test "a real drift is never rewritten", %{user: user, vault: vault} do
    on!()
    n = note(user, vault, "E/Drift.md", "---\ntitle: Hi\n---\nreal body\n")
    hash = old_format!(user, n.id, "---\ntitle: Hi\n---\nother body\n")

    assert NormalizeFrontmatter.normalize_note(user, vault, n.id) == :not_format_only
    assert row(user, n.id).content_hash == hash
  end

  describe "property guard (quoted-key data-loss class)" do
    test "a lost or changed property is never the same" do
      base = "---\nb: 2\n---\nx\n"
      refute BodyDrift.same_yaml?("---\n\"a\": 1\nb: 2\n---\nx\n", base)
      refute BodyDrift.same_yaml?("---\n\"a:b\": 1\nb: 2\n---\nx\n", base)
      refute BodyDrift.same_yaml?("---\nn: 1.0\n---\nx\n", "---\nn: 1\n---\nx\n")

      refute BodyDrift.same_yaml?(
               "---\nn: 12345678901234567890\n---\nx\n",
               "---\nn: 1.2345678901234567e19\n---\nx\n"
             )

      assert BodyDrift.same_yaml?(
               "---\nb: 2\ntags: [a, c]\nb: 2\n---\nx\n",
               "---\nb: 2\ntags:\n  - a\n  - c\n---\nx\n"
             )
    end

    # Whatever the CRDT ingest does with these shapes, the pass either writes
    # a text with exactly the same properties or leaves the note untouched.
    for {label, line} <- [
          quoted: ~s("quoted key": keep me),
          colon: ~s("a:b": keep me),
          long_int: "big: 12345678901234567890",
          one_point_zero: "ratio: 1.0",
          point_five: "half: .5"
        ] do
      test "never loses a property: #{label}", %{user: user, vault: vault} do
        on!()
        original = "---\ntitle: Hi\n#{unquote(line)}\n---\nbody\n"
        n = note(user, vault, "G/#{unquote(label)}.md", original)
        old = "---\ntitle: Hi\n#{unquote(line)}\ntitle: Hi\n---\nbody\n"
        old_hash = old_format!(user, n.id, old)

        outcome =
          capture_log(fn ->
            send(self(), {:outcome, NormalizeFrontmatter.normalize_note(user, vault, n.id)})
          end)

        assert_received {:outcome, result}
        after_row = row(user, n.id)

        assert props(after_row.content) === props(old),
               "#{unquote(label)}: properties changed (#{result})"

        if result == :props_differ do
          assert after_row.content_hash == old_hash
          assert outcome =~ Engram.Crypto.HMAC.hash_id(n.id)
          refute outcome =~ "keep me"
        end
      end
    end
  end

  test "outside the off-peak window the job snoozes", %{user: user} do
    on!()
    Application.put_env(:engram, :frontmatter_normalize_window, {600, 675})
    assert NormalizeFrontmatter.in_window?(~U[2026-12-21 10:00:00Z])
    assert NormalizeFrontmatter.in_window?(~U[2026-12-21 11:14:59Z])
    refute NormalizeFrontmatter.in_window?(~U[2026-12-21 11:15:00Z])
    refute NormalizeFrontmatter.in_window?(~U[2026-12-21 09:59:59Z])

    Application.put_env(:engram, :frontmatter_normalize_window, {0, 0})
    assert {:snooze, s} = perform_job(NormalizeFrontmatter, %{"user_id" => user.id})
    assert s in 1..86_400
  end
end
