defmodule EngramWeb.CrdtCreateShapingTest do
  # First-sync shaping: a vault creating notes in bulk (a first sync, an
  # import) must not delay anyone's live writes, and its create rate is capped
  # per vault with a retryable refusal that names its wait.
  #
  # Prod 2026-11-30: one desktop's first sync pushed ~1,050 creates in one
  # minute; every one queued NoteCommitted, EmbedNote and ExtractNoteLinks,
  # the 0.5 vCPU worker pinned, and job queue time p95 went from ~0.1 s to
  # 20 s for every user.
  use EngramWeb.ChannelCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Crypto, Notes, Vaults}
  alias Engram.Notes.{CrdtBridge, CrdtCheckpoint, Note}
  alias Engram.Repo
  alias Engram.Workers.{EmbedNote, ExtractNoteLinks, NoteCommitted}
  alias EngramWeb.SyncRateLimit

  # Every burst below is a handful of creates, well under a second. 3 s ahead
  # keeps it in one 10 s window; 9 s made nine calls in ten sleep, ~4 s each.
  @burst_ms 3_000

  setup do
    prev = Application.get_env(:engram, :vault_create_rate_limit_override)
    on_exit(fn -> Application.put_env(:engram, :vault_create_rate_limit_override, prev) end)
    on_exit(fn -> EngramWeb.RateLimiter.clear_buckets!() end)

    user = insert(:user)
    # Two vaults of one user: lift the plan's vault cap for this user.
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "Shaping", Ecto.UUID.generate())
    {:ok, other, _} = Vaults.register_vault(user, "Shaping Two", Ecto.UUID.generate())
    %{user: user, vault: vault, other: other}
  end

  defp cap!(burst) do
    Application.put_env(:engram, :vault_create_rate_limit_override, burst)
    EngramWeb.RateLimiter.reset_buckets!(@burst_ms)
  end

  defp join!(user, vault) do
    {:ok, _, joined} =
      subscribe_and_join(
        user_socket(user),
        EngramWeb.CrdtChannel,
        "crdt:#{user.id}:#{vault.id}",
        %{
          "crdt_proto" => 2,
          "client_type" => "obsidian"
        }
      )

    Sandbox.allow(Repo, self(), joined.channel_pid)
    joined
  end

  defp frame(content) do
    doc = CrdtBridge.new_doc()
    :ok = CrdtBridge.ingest_plaintext(doc, content)
    {:ok, update} = Yex.encode_state_as_update(doc)
    {:ok, frame} = Yex.Sync.message_encode({:sync, {:sync_update, update}})
    Base.encode64(frame)
  end

  defp create(socket, id, path) do
    ref =
      push(socket, "crdt_create", %{"doc_id" => id, "path" => path, "b64" => frame("# #{path}")})

    receive do
      %Phoenix.Socket.Reply{ref: ^ref, status: status, payload: payload} -> {status, payload}
    after
      5_000 -> flunk("no reply to crdt_create #{path}")
    end
  end

  defp create!(socket, path) do
    id = Ecto.UUID.generate()
    assert {:ok, %{doc_id: ^id}} = create(socket, id, path)
    id
  end

  # A typed edit as the room persists it: the note's stored doc with its
  # text replaced, checkpointed.
  defp type!(user, vault, note_id, text) do
    {:ok, row} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note_id) end)
    {:ok, state} = Crypto.decrypt_crdt_state(row, user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), text)
    CrdtCheckpoint.checkpoint(user.id, vault.id, note_id, doc)
  end

  defp committed_priority(note_id) do
    [job] = all_enqueued(worker: NoteCommitted, args: %{note_id: note_id})
    job.priority
  end

  # Runs every pending NoteCommitted, the way the `events` queue would.
  defp dispatch_committed! do
    for job <- all_enqueued(worker: NoteCommitted) do
      assert :ok = perform_job(NoteCommitted, job.args)
      Repo.delete_all(from(j in Oban.Job, where: j.id == ^job.id))
    end
  end

  # Oban's fetch order within a queue: priority, then scheduled_at, then id.
  defp fetch_order(worker) do
    Repo.all(
      from(j in Oban.Job,
        where: j.worker == ^inspect(worker) and j.state in ["available", "scheduled"],
        order_by: [asc: j.priority, asc: j.scheduled_at, asc: j.id],
        select: j.args["note_id"]
      )
    )
  end

  describe "bulk lane" do
    test "a bulk batch does not delay a live edit's jobs, in the same vault",
         %{user: user, vault: vault} do
      # A live, already-searchable note the user is editing during the sync.
      {:ok, live} =
        Notes.upsert_note(user, vault, %{"path" => "Live.md", "content" => "a"}, actor: "api")

      Repo.with_tenant!(user.id, fn ->
        Repo.update_all(from(n in Note, where: n.id == ^live.id), set: [embed_hash: "embedded"])
      end)

      Repo.delete_all(Oban.Job)

      EngramWeb.RateLimiter.reset_buckets!(@burst_ms)
      bulk_after = SyncRateLimit.vault_create_bulk_after()
      assert bulk_after >= 1
      socket = join!(user, vault)

      ids = for i <- 1..(bulk_after + 3), do: create!(socket, "Import #{i}.md")
      {early, bulk} = Enum.split(ids, bulk_after)

      # The first few creates of a window are a person making notes: live.
      # Past that the vault is bulk-creating, and its outbox job ranks last.
      assert Enum.map(early, &committed_priority/1) == List.duplicate(0, bulk_after)

      assert Enum.map(bulk, &committed_priority/1) ==
               List.duplicate(EmbedNote.backfill_priority(), 3)

      # The live edit lands AFTER the whole batch was queued.
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Live.md", "content" => "a b"}, actor: "api")

      dispatch_committed!()

      # All three per-write jobs: the live edit's job is fetched before every
      # bulk one, though it was queued last.
      for worker <- [EmbedNote, ExtractNoteLinks] do
        order = fetch_order(worker)
        live_at = Enum.find_index(order, &(&1 == live.id))
        assert is_integer(live_at), "#{inspect(worker)}: no job for the live edit"

        for id <- bulk do
          bulk_at = Enum.find_index(order, &(&1 == id))
          assert is_integer(bulk_at), "#{inspect(worker)}: no job for a bulk create"
          assert live_at < bulk_at, "#{inspect(worker)}: live edit queued behind the bulk batch"
        end
      end
    end

    test "a live create ranks live yet embeds dense at once; a typed edit still defers",
         %{user: user, vault: vault} do
      {:ok, edited} =
        Notes.upsert_note(user, vault, %{"path" => "Edited.md", "content" => "a"}, actor: "api")

      Repo.with_tenant!(user.id, fn ->
        Repo.update_all(from(n in Note, where: n.id == ^edited.id), set: [embed_hash: "embedded"])
      end)

      Repo.delete_all(Oban.Job)
      EngramWeb.RateLimiter.reset_buckets!(@burst_ms)
      socket = join!(user, vault)

      created = create!(socket, "Fresh.md")
      assert committed_priority(created) == 0

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Edited.md", "content" => "a b"}, actor: "api")

      dispatch_committed!()

      # A first index is never a typed edit (embed on settle): its live rank
      # must not defer its dense pass.
      assert [%{priority: 0} = fresh] = all_enqueued(worker: EmbedNote, args: %{note_id: created})
      refute Map.has_key?(fresh.args, "defer_dense")

      assert [%{priority: 0} = edit] =
               all_enqueued(worker: EmbedNote, args: %{note_id: edited.id})

      assert edit.args["defer_dense"] == true
    end

    test "a live edit's link job promotes a pending bulk one for the same note",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "P.md", "content" => "a"}, actor: "api")

      Repo.delete_all(Oban.Job)

      bulk = EmbedNote.backfill_priority()

      {:ok, _} =
        Oban.insert(ExtractNoteLinks.new_debounced(note.id, user.id, false, bulk))

      :ok =
        Engram.Notes.ContentCommit.enqueue_jobs(note.id, user.id,
          embed_priority: 0,
          finalize?: false
        )

      assert [%{priority: 0}] = all_enqueued(worker: ExtractNoteLinks, args: %{note_id: note.id})
    end

    # Only a bulk create's links rank last. A note whose first embed has not
    # run yet (every note for its first ~30 s) still files its embed as
    # backfill, but its links must not wait behind another vault's import.
    test "a write to a not-yet-embedded note keeps its link job live",
         %{user: user, vault: vault} do
      Repo.delete_all(Oban.Job)

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "Fresh.md", "content" => "see [[Other]]"},
          actor: "api"
        )

      assert committed_priority(note.id) == EmbedNote.backfill_priority()
      dispatch_committed!()

      assert [%{priority: 0}] = all_enqueued(worker: ExtractNoteLinks, args: %{note_id: note.id})
    end

    # Staging 2026-12-04 (row 3): a device typing into a note it had just
    # created, every 5 s, while another vault first-synced. 21 of 25 edits
    # ran their NoteCommitted at backfill rank: the note was not embedded
    # yet (its first embed waits for the typing to settle), and the
    # checkpoint ranked by "never embedded" alone.
    test "a typed edit of a not-yet-embedded note ranks live, outside a bulk create",
         %{user: user, vault: vault} do
      EngramWeb.RateLimiter.reset_buckets!(@burst_ms)
      socket = join!(user, vault)
      id = create!(socket, "Typing.md")
      dispatch_committed!()

      :ok = type!(user, vault, id, "# Typing.md\n\nlive edit 1\n")

      assert [%{priority: 0} = job] = all_enqueued(worker: NoteCommitted, args: %{note_id: id})
      # Its first index still embeds dense at once, as the live create did.
      assert job.args["first_index"] == true
      dispatch_committed!()
      assert [%{priority: 0} = embed] = all_enqueued(worker: EmbedNote, args: %{note_id: id})
      refute Map.has_key?(embed.args, "defer_dense")
    end

    # The other side: a vault bulk-creating sends some bodies after the
    # create (a note over the genesis cap goes through the room), and those
    # checkpoints must keep the bulk rank.
    test "a not-yet-embedded note's checkpoint ranks bulk while its vault bulk-creates",
         %{user: user, vault: vault} do
      EngramWeb.RateLimiter.reset_buckets!(@burst_ms)
      socket = join!(user, vault)

      ids =
        for i <- 1..(SyncRateLimit.vault_create_bulk_after() + 1), do: create!(socket, "I#{i}.md")

      dispatch_committed!()

      id = List.last(ids)
      :ok = type!(user, vault, id, "# I.md\n\nbody sent after the create\n")

      assert [%{priority: priority}] = all_enqueued(worker: NoteCommitted, args: %{note_id: id})
      assert priority == EmbedNote.backfill_priority()
    end

    # The same bulk body's link extraction: an over-cap note of a first sync
    # must not promote its links job to rank 0 ahead of every live write's.
    test "a bulk-lane checkpoint keeps its link extraction last",
         %{user: user, vault: vault} do
      EngramWeb.RateLimiter.reset_buckets!(@burst_ms)
      socket = join!(user, vault)

      ids =
        for i <- 1..(SyncRateLimit.vault_create_bulk_after() + 1), do: create!(socket, "L#{i}.md")

      dispatch_committed!()

      id = List.last(ids)
      :ok = type!(user, vault, id, "# L.md\n\nbody sent after the create [[Other]]\n")
      dispatch_committed!()

      assert [%{priority: priority}] =
               all_enqueued(worker: ExtractNoteLinks, args: %{note_id: id})

      assert priority == EmbedNote.backfill_priority()
    end

    # An embedded note's edit ranks live whatever its vault is doing.
    test "an embedded note's checkpoint ranks live while its vault bulk-creates",
         %{user: user, vault: vault} do
      EngramWeb.RateLimiter.reset_buckets!(@burst_ms)
      socket = join!(user, vault)

      ids =
        for i <- 1..(SyncRateLimit.vault_create_bulk_after() + 1), do: create!(socket, "E#{i}.md")

      dispatch_committed!()
      id = List.last(ids)

      Repo.with_tenant!(user.id, fn ->
        Repo.update_all(from(n in Note, where: n.id == ^id), set: [embed_hash: "embedded"])
      end)

      :ok = type!(user, vault, id, "# E.md\n\nedited\n")

      assert [%{priority: 0} = job] = all_enqueued(worker: NoteCommitted, args: %{note_id: id})
      refute job.args["first_index"]
    end
  end

  describe "per-vault create cap" do
    # The cap is a runaway guard: a first sync is where users buy, so the
    # prod-sized one (1,626 files, ~1,050 creates in its peak minute) must
    # never be refused at the default limits.
    test "a 1,600-note first sync never waits on the default cap", %{vault: vault} do
      EngramWeb.RateLimiter.reset_buckets!(@burst_ms)

      for _ <- 1..1_600 do
        assert {:ok, _lane} = SyncRateLimit.admit_vault_create(vault.id)
        :ok = SyncRateLimit.charge_vault_create(vault.id)
      end
    end

    # Prod's peak minute (1,050 creates) held for a whole 10-minute window
    # is a large vault's normal first sync, not a runaway.
    test "a first sync at the peak rate for 10 minutes is never refused", %{vault: vault} do
      EngramWeb.RateLimiter.reset_buckets!(@burst_ms)

      {:allow, _} =
        EngramWeb.RateLimiter.hit(
          "vault_create_10m:#{vault.id}",
          600_000,
          1_000_000,
          :other,
          10_500
        )

      assert {:ok, :bulk} = SyncRateLimit.admit_vault_create(vault.id)
    end

    test "past the cap a create is refused retryably, and every note lands after the reset",
         %{user: user, vault: vault, other: other} do
      cap!(3)
      socket = join!(user, vault)
      for i <- 1..3, do: create!(socket, "N#{i}.md")

      refused = Ecto.UUID.generate()

      assert {:error, %{reason: "rate_limited", retry_after_ms: ms}} =
               create(socket, refused, "N4.md")

      assert is_integer(ms) and ms > 0 and ms <= 60_000
      assert {:error, :not_found} = Notes.get_note_by_id(user, vault, refused)

      # A refusal spends nothing: it is retried, not counted twice.
      assert {:error, %{reason: "rate_limited"}} = create(socket, refused, "N4.md")

      # A rename is not a create: the cap never blocks one.
      [first | _] =
        Repo.with_tenant!(user.id, fn ->
          Repo.all(from(n in Notes.scoped_live(user, vault), select: n.id))
        end)

      assert {:ok, %{doc_id: ^first}} = create(socket, first, "Renamed.md")

      # Two vaults of one user: each has its own budget.
      other_socket = join!(user, other)
      create!(other_socket, "Elsewhere.md")

      # The window resets: the refused create now lands, body and all.
      EngramWeb.RateLimiter.reset_buckets!(@burst_ms)
      assert {:ok, %{doc_id: ^refused}} = create(socket, refused, "N4.md")
      assert {:ok, %{content: "# N4.md"}} = Notes.get_note_by_id(user, vault, refused)

      assert Repo.with_tenant!(user.id, fn ->
               Repo.aggregate(
                 where(Notes.scoped_live(user, vault), [n], n.kind == "note"),
                 :count
               )
             end) == 4
    end
  end
end
