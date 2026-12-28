defmodule Engram.Workers.EmbedNoteSystemParkTest do
  # #3404: users pay only for what they write or edit. A Free note the system
  # parked, re-read or rebuilt is ours, under the daily maintenance ceiling;
  # one the user wrote stays on the user's bucket whatever else touches it.
  #
  # async: false: limits_enforced and the ceiling are global app env.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]
  import Engram.IndexingTestHelpers
  import Mox

  alias Engram.Billing.LimitKeys
  alias Engram.Billing.OverrideCache
  alias Engram.EmbedAllowance
  alias Engram.Notes
  alias Engram.Notes.Note
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.UsageMeters
  alias Engram.Vaults
  alias Engram.Workers.{EmbedNote, RebuildStaleNote, ReconcileEmbeddings, WakeBudgetParked}

  setup :verify_on_exit!

  # Healthy for every read: the maintenance pacer (`Rebuild.pace/1`) lets go.
  @healthy ~s({"result": {"status": "green", "optimizer_status": "ok",
              "summary": {"queued_points": 0}}})

  setup do
    put_env(:limits_enforced, true)

    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

    Bypass.stub(bypass, :any, :any, fn conn ->
      body = if conn.method == "GET", do: @healthy, else: ~s({"result": true})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, body)
    end)

    test_pid = self()

    embed = fn texts ->
      send(test_pid, {:embedded, length(texts)})
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end

    stub(Engram.MockEmbedder, :embed_texts, embed)
    stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts -> embed.(texts) end)

    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp put_env(key, value) do
    prev = Application.fetch_env(:engram, key)
    Application.put_env(:engram, key, value)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:engram, key, v)
        :error -> Application.delete_env(:engram, key)
      end
    end)
  end

  defp cap, do: LimitKeys.default_for(:embed_token_bucket, :free)

  defp set_bucket(user, tokens) do
    _ = UsageMeters.add_embed_tokens(user.id, 1)

    Repo.update_all(from(m in UsageMeters.Meter, where: m.user_id == ^user.id),
      set: [embed_bucket_tokens: tokens * 1.0, embed_bucket_at: DateTime.utc_now()]
    )
  end

  defp content(name), do: "# #{name}\n\n#{String.duplicate("#{name} words ", 60)}"

  defp reload(note), do: Engram.Fixtures.raw_note!(note.id)

  defp set!(note, fields) do
    Repo.update_all(from(n in Note, where: n.id == ^note.id), [set: fields],
      skip_tenant_check: true
    )
  end

  defp days_ago(n), do: DateTime.add(DateTime.utc_now(), -n, :day)

  # The user's own write, refused by an empty bucket: keyword-only, parked.
  defp user_park(user, vault, name) do
    set_bucket(user, 0)

    note =
      Engram.Fixtures.insert_note!(user, vault, %{path: "#{name}.md", content: content(name)})

    assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: user.id})
    assert %{embed_budget_parked: true, dense_indexed_hash: nil} = parked = reload(note)
    # The write's own debounced job.
    Repo.delete_all(Oban.Job)
    parked
  end

  # As the pre-#3403 sweep left it: written long ago, parked yesterday.
  defp system_park(user, vault, name) do
    note = user_park(user, vault, name)
    set!(note, updated_at: days_ago(30), embed_budget_parked_at: days_ago(1))
    reload(note)
  end

  # Keyword-only and not parked, as an older release left it.
  defp keyword_only(user, vault, name) do
    note = user_park(user, vault, name)

    set!(note,
      updated_at: days_ago(30),
      embed_budget_parked: nil,
      embed_budget_parked_at: nil,
      embed_budget_need: nil,
      embed_retry_after: nil
    )

    reload(note)
  end

  # The tests that edit all edit `Note.md`.
  defp edit(user, vault, text) do
    attrs = %{"path" => "Note.md", "content" => text, "mtime" => 2_000.0}
    {:ok, _} = Notes.upsert_note(user, vault, attrs, actor: "api")
    :ok
  end

  defp reread(note) do
    perform_job(RebuildStaleNote, %{
      note_id: note.id,
      user_id: note.user_id,
      upgrade: true,
      key_aliases: true
    })
  end

  defp reverify, do: perform_job(ReconcileEmbeddings, %{"mode" => "reverify"})

  defp system_jobs,
    do: for(j <- all_enqueued(worker: RebuildStaleNote), j.args["system_park"], do: j)

  defp assert_dense(note),
    do: assert(reload(note).dense_indexed_hash == reload(note).content_hash)

  defp override(user, key, v) do
    insert(:user_limit_override, user: user, key: key, value: %{"v" => v})
    OverrideCache.evict(user.id)
    Engram.Accounts.get_user_with_subscription(user.id)
  end

  describe "a note the system parked" do
    test "the wake leaves it, and never on the user's bucket", %{user: user, vault: vault} do
      ours = system_park(user, vault, "Ours")
      theirs = user_park(user, vault, "Theirs")
      set_bucket(user, cap())

      assert :ok = perform_job(WakeBudgetParked, %{user_id: user.id})

      assert reload(ours).embed_budget_parked == true
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => ours.id})
      assert reload(theirs).embed_budget_parked == nil
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => theirs.id})
    end

    test "the daily re-verify gives it its vectors, unmetered", %{user: user, vault: vault} do
      note = system_park(user, vault, "Note")
      set_bucket(user, cap())
      used = UsageMeters.lifetime_embed_tokens(user.id)

      assert :ok = reverify()
      assert [job] = system_jobs()

      assert %{"unmetered" => true, "budget_points" => points, "budget_tokens" => tokens} =
               job.args

      assert points > 0 and tokens > 0

      # Still parked until the pass commits, and queued once.
      assert reload(note).embed_budget_parked == true
      assert ReconcileEmbeddings.wake_system_parks() == 0

      assert :ok = perform_job(RebuildStaleNote, job.args)

      assert_received {:embedded, _}
      assert_dense(note)
      assert reload(note).embed_budget_parked == nil
      assert UsageMeters.lifetime_embed_tokens(user.id) == used
      assert UsageMeters.bucket_available(user.id, cap()) == cap()
    end

    # A job an older release's wake queued: no `system_park` arg.
    test "a pass already woken parks it again instead of spending", %{user: user, vault: vault} do
      note = system_park(user, vault, "Note")
      set!(note, embed_budget_parked: nil, embed_retry_after: nil)
      set_bucket(user, cap())

      assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: user.id})

      refute_received {:embedded, _}
      assert UsageMeters.bucket_available(user.id, cap()) == cap()
      assert reload(note).embed_budget_parked == true
      assert EmbedAllowance.system_park?(reload(note))
    end

    test "it does not hold up the user's new note", %{user: user, vault: vault} do
      _ours = system_park(user, vault, "Ours")
      set_bucket(user, cap())
      new = Engram.Fixtures.insert_note!(user, vault, %{path: "New.md", content: content("New")})

      assert :ok = perform_job(EmbedNote, %{note_id: new.id, user_id: user.id})

      assert_dense(new)
      assert UsageMeters.bucket_available(user.id, cap()) < cap()
    end

    test "it shares the first promotions' half of the daily token ceiling", %{
      user: user,
      vault: vault
    } do
      notes = for i <- 1..4, do: system_park(user, vault, "N#{i}")
      for n <- notes, do: set!(n, embed_budget_need: 100)

      # Half of 500 is 250: two notes of 100, and nothing more that day.
      put_env(:maintenance_tokens_per_day, 500)
      assert ReconcileEmbeddings.wake_system_parks() == 2
      assert ReconcileEmbeddings.wake_system_parks() == 0

      # The ceiling at 0 stops them all.
      put_env(:maintenance_tokens_per_day, 0)
      Repo.delete_all(Oban.Job)
      assert ReconcileEmbeddings.wake_system_parks() == 0
    end

    # Every try may have been paid, so a failed one is not repeated that day.
    test "it is tried once a day, whatever came of it", %{user: user, vault: vault} do
      _note = system_park(user, vault, "Note")
      assert ReconcileEmbeddings.wake_system_parks() == 1

      Repo.update_all(Oban.Job, set: [state: "discarded"])
      assert ReconcileEmbeddings.wake_system_parks() == 0
    end

    # A format-only rewrite moves both hashes and keeps `updated_at`.
    for {name, fields} <- [
          current: [content_hash: "rewritten", embed_hash: "rewritten"],
          lost_points: [content_hash: "rewritten", embed_hash: nil]
        ] do
      test "a job for text since replaced does not run (#{name})", %{user: user, vault: vault} do
        note = system_park(user, vault, "Note")
        assert ReconcileEmbeddings.wake_system_parks() == 1
        [job] = system_jobs()

        set!(note, unquote(fields))
        assert EmbedAllowance.system_park?(reload(note))
        assert :ok = perform_job(RebuildStaleNote, job.args)

        refute_received {:embedded, _}
        assert reload(note).embed_budget_parked == true
      end
    end

    test "a user has at most 2,000 points of it a day", %{user: user, vault: vault} do
      note = system_park(user, vault, "Note")

      # Today's unmetered points, already spent on another note.
      spent = %{
        note_id: Ecto.UUID.generate(),
        user_id: user.id,
        unmetered: true,
        budget_points: 2_000,
        budget_tokens: 1
      }

      {:ok, _} = Oban.insert(RebuildStaleNote.new(spent))
      assert ReconcileEmbeddings.wake_system_parks() == 0

      Repo.delete_all(Oban.Job)
      assert ReconcileEmbeddings.wake_system_parks() == 1
      assert [%{args: %{"note_id" => id}}] = system_jobs()
      assert id == note.id
    end
  end

  # Two shapes whose hashes SQL's `=` never matches: the index points were lost
  # (`Indexing.flag_notes_for_rebuild/2`), and a legacy row with no checkpoint.
  describe "a system park with a NULL hash" do
    for {name, fields} <- [
          lost_points: [embed_hash: nil],
          never_checkpointed: [content_hash: nil]
        ] do
      test "#{name}: still woken, unmetered", %{user: user, vault: vault} do
        note = system_park(user, vault, "Note")
        set!(note, unquote(fields))
        set_bucket(user, cap())

        assert ReconcileEmbeddings.wake_system_parks() == 1
        [job] = system_jobs()
        assert :ok = perform_job(RebuildStaleNote, job.args)

        assert_received {:embedded, _}
        assert %{embed_budget_parked: nil, dense_indexed_hash: <<_::binary>>} = reload(note)
        assert UsageMeters.bucket_available(user.id, cap()) == cap()
      end

      test "#{name}: the same shape the user wrote is not free", %{user: user, vault: vault} do
        note = user_park(user, vault, "Note")
        set!(note, unquote(fields))
        assert ReconcileEmbeddings.wake_system_parks() == 0

        set!(note, embed_budget_parked: nil, embed_retry_after: nil)
        set_bucket(user, cap())
        assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: user.id})

        assert_received {:embedded, _}
        assert UsageMeters.bucket_available(user.id, cap()) < cap()
      end

      test "#{name}: edited while the job is queued, metered", %{user: user, vault: vault} do
        note = system_park(user, vault, "Note")
        set!(note, unquote(fields))
        assert ReconcileEmbeddings.wake_system_parks() == 1
        [job] = system_jobs()

        set_bucket(user, cap())
        edit(user, vault, content("Edited"))
        assert :ok = perform_job(RebuildStaleNote, job.args)

        assert_received {:embedded, _}
        assert UsageMeters.bucket_available(user.id, cap()) < cap()
      end
    end

    # Its need may be only what a partial pass left over; now every chunk is.
    test "lost points count in full against the ceiling", %{user: user, vault: vault} do
      note = system_park(user, vault, "Note")
      set!(note, embed_hash: nil, embed_budget_need: 1)

      assert ReconcileEmbeddings.wake_system_parks() == 1
      assert [%{args: %{"budget_tokens" => tokens}}] = system_jobs()
      assert tokens > 1
    end

    # A poison cooldown or the crash guard clears the flag and keeps the time.
    test "a plain pass over it spends nothing", %{user: user, vault: vault} do
      note = system_park(user, vault, "Note")
      set!(note, embed_hash: nil, embed_budget_parked: nil, embed_retry_after: nil)
      set_bucket(user, cap())

      assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: user.id})

      refute_received {:embedded, _}
      assert UsageMeters.bucket_available(user.id, cap()) == cap()

      # Indexed for keywords again, and ours to finish.
      row = reload(note)
      assert row.embed_hash == row.content_hash
      assert ReconcileEmbeddings.wake_system_parks() == 1
    end
  end

  describe "a note the user wrote" do
    test "its refused write is never freed by the daily re-verify", %{user: user, vault: vault} do
      note = user_park(user, vault, "Note")
      refute EmbedAllowance.system_park?(note)

      # However long it waits: what counts is that it was parked at the write.
      set!(note, updated_at: days_ago(90), embed_budget_parked_at: days_ago(90))
      assert :ok = reverify()
      assert system_jobs() == []
      assert reload(note).embed_budget_parked == true
    end

    test "edited while the system's job is queued: metered", %{user: user, vault: vault} do
      _note = system_park(user, vault, "Note")
      assert ReconcileEmbeddings.wake_system_parks() == 1
      [job] = system_jobs()

      set_bucket(user, cap())
      edit(user, vault, content("Edited"))
      assert :ok = perform_job(RebuildStaleNote, job.args)

      assert_received {:embedded, _}
      assert UsageMeters.bucket_available(user.id, cap()) < cap()
    end

    test "edited and refused before the system's job runs: not embedded free", %{
      user: user,
      vault: vault
    } do
      note = system_park(user, vault, "Note")
      assert ReconcileEmbeddings.wake_system_parks() == 1
      [job] = system_jobs()

      set_bucket(user, 0)
      edit(user, vault, content("Edited"))
      assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: user.id})
      assert :ok = perform_job(RebuildStaleNote, job.args)

      refute_received {:embedded, _}
      assert reload(note).dense_indexed_hash == nil
      refute EmbedAllowance.system_park?(reload(note))
    end

    test "edited and put back: the user's again, not free", %{user: user, vault: vault} do
      note = system_park(user, vault, "Note")
      assert ReconcileEmbeddings.wake_system_parks() == 1
      [job] = system_jobs()

      edit(user, vault, content("Edited"))
      edit(user, vault, content("Note"))
      assert reload(note).content_hash == note.content_hash
      assert :ok = perform_job(RebuildStaleNote, job.args)

      refute_received {:embedded, _}
      refute EmbedAllowance.system_park?(reload(note))
    end

    test "a key alias re-read does not free its refused write", %{user: user, vault: vault} do
      note = user_park(user, vault, "Note")
      set_bucket(user, cap())

      assert :ok = reread(note)
      refute_received {:embedded, _}
      refute EmbedAllowance.system_park?(reload(note))

      # Its own wake pays, from the user's bucket.
      assert :ok = perform_job(WakeBudgetParked, %{user_id: user.id})
      assert [job] = all_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
      assert :ok = perform_job(EmbedNote, job.args)
      assert_dense(note)
      assert UsageMeters.bucket_available(user.id, cap()) < cap()
    end
  end

  describe "the system's own pass over a keyword-only note" do
    test "a key alias or title re-read spends nothing", %{user: user, vault: vault} do
      note = keyword_only(user, vault, "Note")
      set_bucket(user, cap())

      assert :ok = reread(note)

      refute_received {:embedded, _}
      assert UsageMeters.bucket_available(user.id, cap()) == cap()
      assert EmbedAllowance.system_park?(reload(note))

      # Its vectors are then ours to pay.
      assert ReconcileEmbeddings.wake_system_parks() == 1
    end

    test "an old-chunker rebuild after a vault restore spends nothing", %{
      user: user,
      vault: vault
    } do
      note = keyword_only(user, vault, "Note")
      set!(note, chunker_version: 3)
      {:ok, _} = Vaults.delete_vault(user, vault.id)
      {:ok, _} = Vaults.restore_vault(user, vault.id)
      Repo.delete_all(Oban.Job)
      Engram.DataMigrations.reset_cache()
      set_bucket(user, cap())

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert [job] = all_enqueued(worker: RebuildStaleNote)
      assert job.args["note_id"] == note.id
      assert :ok = perform_job(RebuildStaleNote, job.args)

      refute_received {:embedded, _}
      assert UsageMeters.bucket_available(user.id, cap()) == cap()
      row = reload(note)
      assert row.chunker_version == elem(Engram.Rebuild.target_versions(), 0)
      assert EmbedAllowance.system_park?(row)
    end

    test "a dense note is re-read as before: unmetered, still dense", %{user: user, vault: vault} do
      set_bucket(user, cap())
      note = Engram.Fixtures.insert_note!(user, vault, %{path: "D.md", content: content("D")})
      assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: user.id})
      used = UsageMeters.lifetime_embed_tokens(user.id)
      clear_vector_cache()

      assert :ok = reread(note)

      assert_dense(note)
      assert UsageMeters.lifetime_embed_tokens(user.id) == used
    end
  end

  describe "an unusable override" do
    test "stops embeds and wakes nothing: both readers agree", %{user: user, vault: vault} do
      note = user_park(user, vault, "Note")
      user = override(user, "embed_token_bucket", "2000")

      assert :ok = perform_job(WakeBudgetParked, %{user_id: user.id})
      assert reload(note).embed_budget_parked == true
      assert all_enqueued(worker: EmbedNote) == []

      set!(note, embed_budget_parked: nil, embed_retry_after: nil)
      assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: user.id})
      refute_received {:embedded, _}
      assert reload(note).embed_budget_parked == true
      # No clock to wait for: the daily backstop finds it once it is fixed.
      assert all_enqueued(worker: WakeBudgetParked) == []
      assert EmbedAllowance.of(user) == {:bucket, 0}
    end

    test "of the daily ceiling is a ceiling of 0, not none", %{user: user} do
      insert(:subscription, user: user, tier: "pro", status: "active")
      assert {:ceiling, 0} = EmbedAllowance.of(override(user, "embed_tokens_per_day", "2000"))
    end

    test "a -1 override still lifts the bucket", %{user: user} do
      assert EmbedAllowance.of(override(user, "embed_token_bucket", -1)) == :unmetered
    end
  end

  # The SQL and the struct predicate are one rule.
  test "system_park?/1 and system_park/0 agree", %{user: user, vault: vault} do
    note = user_park(user, vault, "Note")
    now = DateTime.utc_now()

    for {parked_at, expected} <- [
          {nil, false},
          {DateTime.add(now, -3_600), false},
          {DateTime.add(now, 86_399), false},
          {DateTime.add(now, 86_401), true}
        ] do
      set!(note, updated_at: now, embed_budget_parked_at: parked_at)
      query = from(n in Note, where: n.id == ^note.id, where: ^EmbedAllowance.system_park())
      assert EmbedAllowance.system_park?(reload(note)) == expected
      assert Repo.exists?(query, skip_tenant_check: true) == expected
    end
  end
end
