defmodule Engram.EmbedSpendLabelsTest do
  @moduledoc """
  Step 1 of the embed-overspend work: the token counter and the pass counter
  carry `actor` (who wrote the note), `merged` (the pass sent a merged chunk
  group) and, for priority-9 jobs, the real reason instead of `reconcile`.
  Closed enums only, no ids.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox

  alias Engram.Embedders.UsageLabels
  alias Engram.Notes.ContentCommit
  alias Engram.ServiceConfig
  alias Engram.Workers.{EmbedNote, NoteCommitted}

  @pad String.duplicate("lorem ipsum dolor ", 30)

  defp sections(n) do
    "# Big\n\n" <>
      Enum.map_join(1..n, "\n\n", fn i -> "## S#{i}\n\nsection#{i} body text here. #{@pad}" end)
  end

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

    Bypass.stub(bypass, :any, :any, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)

    test_pid = self()

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      send(test_pid, {:labels, UsageLabels.current()})
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    prev = Application.get_env(:engram, :limits_enforced)
    Application.put_env(:engram, :limits_enforced, true)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:engram, :limits_enforced),
        else: Application.put_env(:engram, :limits_enforced, prev)
    end)

    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user, is_default: true)
    %{user: user, vault: vault}
  end

  defp insert_note(ctx, content) do
    note = Engram.Fixtures.insert_note!(ctx.user, ctx.vault, %{path: "Big.md", content: content})
    {:ok, note} = Engram.Crypto.maybe_decrypt_note_fields(note, ctx.user)
    note
  end

  describe "UsageLabels" do
    test "actor and merged ride the pass; merged defaults false, actor :system" do
      UsageLabels.with_labels(:free, :edit, fn ->
        assert %{actor: :system, merged: false} = UsageLabels.current()
        UsageLabels.set_merged(true)
        assert %{merged: true} = UsageLabels.current()
      end)

      UsageLabels.with_labels(:paid, :edit, [actor: :mcp], fn ->
        assert %{actor: :mcp, tier: :paid} = UsageLabels.current()
      end)

      assert %{actor: :none, merged: :none} = UsageLabels.current()
    end

    test "an actor outside the enum reads :none" do
      UsageLabels.with_labels(:free, :edit, [actor: "bob"], fn ->
        assert %{actor: :none} = UsageLabels.current()
      end)
    end

    test "actor_for/1 maps the write's history actor and surface" do
      assert UsageLabels.actor_for(actor: "mcp") == :mcp
      assert UsageLabels.actor_for(actor: "api:abc") == :rest
      assert UsageLabels.actor_for(actor: "sync", surface: "web") == :web
      assert UsageLabels.actor_for(actor: "sync", surface: "obsidian_sync") == :plugin
      assert UsageLabels.actor_for(actor: "sync") == :plugin
      assert UsageLabels.actor_for(actor: "system") == :system
      assert UsageLabels.actor_for(actor: "maintenance") == :system
      assert UsageLabels.actor_for([]) == :system
    end
  end

  describe "embed_trigger/1 for priority-9 jobs" do
    defp job(args, extra \\ %{}) do
      struct(
        Oban.Job,
        Map.merge(
          %{
            worker: "Engram.Workers.EmbedNote",
            attempt: 1,
            priority: EmbedNote.backfill_priority(),
            args: args
          },
          extra
        )
      )
    end

    test "each reason maps to its own trigger; no reason is the real sweep" do
      for {reason, trigger} <- [
            {"first_sync", :first_sync},
            {"budget_wake", :budget_wake},
            {"restore", :restore},
            {"dek_guard", :dek_guard},
            {"poison_retry", :poison_retry},
            {"reconcile", :reconcile}
          ] do
        assert EmbedNote.embed_trigger(job(%{"reason" => reason})) == trigger
      end

      assert EmbedNote.embed_trigger(job(%{})) == :reconcile
      assert EmbedNote.embed_trigger(job(%{"reason" => "bogus"})) == :reconcile
      # The old name never shipped a 429: those snooze, never reach the park.
      assert EmbedNote.embed_trigger(job(%{"reason" => "retry_429"})) == :reconcile
    end

    test "a reason never overrides an interactive job or a retry" do
      assert EmbedNote.embed_trigger(job(%{"reason" => "restore"}, %{priority: 0})) == :edit
      assert EmbedNote.embed_trigger(job(%{"reason" => "restore"}, %{attempt: 2})) == :retry
    end
  end

  describe "job args" do
    test "new_debounced carries actor and reason as strings" do
      cs = EmbedNote.new_debounced("n1", "u1", actor: :mcp, reason: :restore)
      assert cs.changes.args == %{note_id: "n1", user_id: "u1", actor: "mcp", reason: "restore"}

      bare = EmbedNote.new_debounced("n1", "u1")
      assert bare.changes.args == %{note_id: "n1", user_id: "u1"}
    end

    test "a first-index job (priority 9) is filed under first_sync with the writer's actor" do
      :ok =
        ContentCommit.enqueue_jobs("n1", Ecto.UUID.generate(),
          embed_priority: EmbedNote.backfill_priority(),
          embed_actor: :plugin,
          finalize?: false
        )

      assert [%{args: %{"actor" => "plugin", "reason" => "first_sync"}}] =
               all_enqueued(worker: EmbedNote)
    end

    test "NoteCommitted carries the actor to the dispatcher and back" do
      job =
        NoteCommitted.job("n1", Ecto.UUID.generate(),
          embed_priority: 0,
          finalize?: false,
          embed_actor: :web
        )

      assert job.changes.args.embed_actor == "web"
    end

    test "a CRDT checkpoint's commit is filed under the sync client, not system", ctx do
      {:ok, note} =
        Engram.Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "Ck.md", "content" => "base"},
          actor: "sync"
        )

      Repo.delete_all(Oban.Job)

      {:ok, raw} = Repo.with_tenant(ctx.user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
      {:ok, state} = Engram.Crypto.decrypt_crdt_state(raw, ctx.user)
      {:ok, doc} = Engram.Notes.CrdtBridge.doc_from_state(state)

      :ok =
        Engram.Notes.CrdtBridge.diff_into_text(
          Yex.Doc.get_text(doc, Engram.Notes.CrdtBridge.text_name()),
          "typed"
        )

      :ok = Engram.Notes.CrdtCheckpoint.checkpoint(ctx.user.id, ctx.vault.id, note.id, doc)

      assert [%{args: %{"embed_actor" => "plugin"}}] = all_enqueued(worker: NoteCommitted)
    end

    test "a restore's bulk jobs say restore" do
      user_id = Ecto.UUID.generate()
      :ok = ContentCommit.enqueue_jobs_bulk([{Ecto.UUID.generate(), 9}], user_id)
      assert [%{args: %{"reason" => "restore"}}] = all_enqueued(worker: EmbedNote)
    end
  end

  describe "an indexing pass" do
    test "labels Voyage calls with the job's actor; a plain note is not merged", ctx do
      note = insert_note(ctx, sections(3))

      {:ok, _, _, _} =
        Engram.Indexing.index_note_with_usage(note, ctx.vault, ctx.user,
          embed_trigger: :edit,
          embed_actor: :mcp
        )

      assert_received {:labels, %{actor: :mcp, merged: false, trigger: :edit}}
    end

    test "a pass that sends a merged group labels its Voyage calls merged: true", ctx do
      note = insert_note(ctx, sections(200))

      {:ok, _, _, _} =
        Engram.Indexing.index_note_with_usage(note, ctx.vault, ctx.user, embed_actor: :plugin)

      assert_received {:labels, %{actor: :plugin, merged: true}}
    end
  end

  describe "the pass event" do
    test "carries actor and merged, from the job", ctx do
      test_pid = self()
      id = "spend-labels-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        [:engram, :embed, :pass],
        fn _e, _m, meta, _ -> send(test_pid, {:pass, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      note = insert_note(ctx, sections(200))

      perform_job(EmbedNote, %{
        "note_id" => note.id,
        "user_id" => note.user_id,
        "actor" => "mcp",
        "reason" => "restore"
      })

      assert_received {:pass, %{outcome: :embedded, actor: :mcp, merged: true, trigger: :edit}}
    end

    test "a priority-9 job reports its reason as the trigger", ctx do
      test_pid = self()
      id = "spend-labels-p9-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        [:engram, :embed, :pass],
        fn _e, _m, meta, _ -> send(test_pid, {:pass, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      note = insert_note(ctx, sections(3))

      perform_job(
        EmbedNote,
        %{"note_id" => note.id, "user_id" => note.user_id, "reason" => "budget_wake"},
        priority: EmbedNote.backfill_priority()
      )

      assert_received {:pass, %{trigger: :budget_wake, actor: :system, merged: false}}
    end
  end

  test "both counters register the new tags" do
    metrics = fn plugin ->
      [otp_app: :engram]
      |> then(&Engram.Test.PromExMetrics.of(plugin, &1))
      |> Map.fetch!(:metrics)
    end

    passes =
      Enum.find(
        metrics.(Engram.PromEx.Indexing),
        &(&1.name == [:engram, :prom_ex, :indexing, :embed_passes, :total])
      )

    tokens =
      Enum.find(
        metrics.(Engram.PromEx.Voyage),
        &(&1.name == [:engram, :prom_ex, :voyage, :embed, :tokens, :total])
      )

    assert passes.tags == [:outcome, :trigger, :actor, :merged]
    assert tokens.tags == [:purpose, :model, :tier, :trigger, :actor, :merged]
  end
end
