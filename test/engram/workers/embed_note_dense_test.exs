defmodule Engram.Workers.EmbedNoteDenseTest do
  @moduledoc """
  Embed on settle: a typed edit re-indexes the keyword leg on every save (the
  `EmbedNote` pass, same 30 s settle as before) but sends nothing to Voyage;
  the dense leg waits for the note to settle (`EmbedNoteDense`: 5 minutes
  quiet, at most every 30 minutes while editing continues).
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]
  import Mox

  alias Engram.Crypto
  alias Engram.Notes
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Test.NoteCommittedDispatch
  alias Engram.Workers.EmbedNote
  alias Engram.Workers.EmbedNoteDense

  setup :verify_on_exit!

  # Over 512 B a section, so each section is its own chunk.
  @pad String.duplicate(" filler words here", 30)
  @pass_event [:engram, :embed, :pass]
  @rename_event [:engram, :indexing, :rename_embed]

  defp content(first) do
    "# Plan\n\n## One\n\n#{first}#{@pad}\n\n" <>
      "## Two\n\nThe second section stays.#{@pad}\n"
  end

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    test_pid = self()

    Bypass.stub(bypass, :any, :any, fn conn ->
      {:ok, _body, conn} = Plug.Conn.read_body(conn, length: 10_000_000)

      if conn.method == "PUT" and String.ends_with?(conn.request_path, "/points"),
        do: send(test_pid, :points_upserted)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      send(test_pid, {:embedded, texts})
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    for {key, val} <- [
          embed_settle_seconds: 30,
          embed_dense_settle_seconds: 300,
          embed_dense_max_wait_seconds: 1_800
        ] do
      prev = Application.get_env(:engram, key)
      Application.put_env(:engram, key, val)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:engram, key),
          else: Application.put_env(:engram, key, prev)
      end)
    end

    id = "embed-pass-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      @pass_event,
      fn _e, m, meta, _ -> send(test_pid, {:pass, meta.outcome, meta.trigger, m.count}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    note =
      Engram.Fixtures.insert_note!(user, vault, %{path: "Plan.md", content: content("draft 0")})

    # The first index of a new note is dense at once, as before.
    assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: user.id})
    assert [_ | _] = drain_embedded()
    flush()
    Repo.delete_all(Oban.Job)

    %{user: user, vault: vault, note: note}
  end

  # Each Voyage call's texts, in order.
  defp embed_calls do
    receive do
      {:embedded, texts} -> [texts | embed_calls()]
    after
      0 -> []
    end
  end

  defp drain_embedded, do: Enum.concat(embed_calls())

  defp drain_passes do
    receive do
      {:pass, outcome, trigger, _count} -> [{outcome, trigger} | drain_passes()]
    after
      0 -> []
    end
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  # A typed save (plugin or web editor) and the jobs its outbox dispatches.
  defp type_save(ctx, first, actor \\ "api"), do: save_content(ctx, content(first), actor)

  defp save_content(ctx, content, actor \\ "api") do
    {:ok, _} =
      Notes.upsert_note(
        ctx.user,
        ctx.vault,
        %{
          "path" => "Plan.md",
          "content" => content,
          "mtime" => 1_000.0 + System.unique_integer([:positive])
        },
        actor: actor
      )

    _ = NoteCommittedDispatch.run()
    :ok
  end

  defp pending(worker, note) do
    Repo.all(
      from(j in Oban.Job,
        where:
          j.worker == ^inspect(worker) and
            j.state in ["available", "scheduled", "retryable"] and
            fragment("? ->> 'note_id' = ?", j.args, ^note.id)
      )
    )
  end

  # Runs the pending keyword pass the way a node would, then drops its row.
  defp run_keyword_pass(note) do
    [job] = pending(EmbedNote, note)
    assert :ok = perform_job(EmbedNote, job.args)
    Repo.delete!(job)
  end

  defp run_dense(note, at \\ DateTime.utc_now()) do
    [job] = pending(EmbedNoteDense, note)
    result = EmbedNoteDense.perform(%{job | attempt: 1, attempted_at: at})
    Repo.delete!(job)
    result
  end

  defp secs_from_now(%DateTime{} = at), do: DateTime.diff(at, DateTime.utc_now(), :second)

  describe "keyword pass on every save" do
    test "a typed save indexes the keyword leg at the usual settle and calls no embedder",
         %{note: note} = ctx do
      :ok = type_save(ctx, "draft 1")

      [job] = pending(EmbedNote, note)
      # Keyword freshness is unchanged: the same 30 s settle as before.
      assert secs_from_now(job.scheduled_at) in 25..35
      assert job.args["defer_dense"] == true

      run_keyword_pass(note)

      assert drain_embedded() == []
      assert_received :points_upserted
      stamped = Engram.Fixtures.raw_note!(note.id)
      assert stamped.embed_hash == stamped.content_hash
      assert is_nil(stamped.dense_indexed_hash)
      assert [{:deferred, :edit}] = drain_passes()

      [dense] = pending(EmbedNoteDense, note)
      assert secs_from_now(dense.scheduled_at) in 290..300
    end

    test "every save in a burst re-indexes keywords, none reaches Voyage", %{note: note} = ctx do
      for n <- 1..3 do
        :ok = type_save(ctx, "draft #{n}")
        run_keyword_pass(note)
        assert_received :points_upserted
      end

      assert drain_embedded() == []
      assert length(pending(EmbedNoteDense, note)) == 1
    end

    test "an MCP (agent) write still embeds at once (#2294)", %{note: note} = ctx do
      :ok = type_save(ctx, "agent draft", "mcp")
      [job] = pending(EmbedNote, note)
      refute Map.has_key?(job.args, "defer_dense")

      run_keyword_pass(note)
      assert [_ | _] = drain_embedded()
      assert pending(EmbedNoteDense, note) == []
    end

    test "an agent write onto a pending typed edit drops its deferral", %{note: note} = ctx do
      :ok = type_save(ctx, "typed")
      :ok = type_save(ctx, "agent", "mcp")

      [job] = pending(EmbedNote, note)
      refute Map.has_key?(job.args, "defer_dense")
    end
  end

  describe "dense pass on settle" do
    test "rapid edits within 5 minutes produce one dense embed", %{note: note} = ctx do
      for n <- 1..4 do
        :ok = type_save(ctx, "rapid #{n}")
        run_keyword_pass(note)
      end

      assert drain_embedded() == []
      _ = drain_passes()

      # Five quiet minutes later.
      assert :ok = run_dense(note, DateTime.add(DateTime.utc_now(), 301, :second))
      assert [_ | _] = drain_embedded()
      assert [{:embedded, :settle}] = drain_passes()

      stamped = Engram.Fixtures.raw_note!(note.id)
      assert stamped.dense_indexed_hash == stamped.content_hash
      assert pending(EmbedNoteDense, note) == []
    end

    test "continuous edits force at most one dense embed per 30 minutes", %{note: note} = ctx do
      :ok = type_save(ctx, "long 1")
      run_keyword_pass(note)

      # The burst began 29 minutes ago: the next save clamps the dense pass
      # to the 30 minute ceiling instead of pushing it out 5 minutes.
      [dense] = pending(EmbedNoteDense, note)
      start = DateTime.add(DateTime.utc_now(), -(29 * 60), :second)
      Repo.update_all(from(j in Oban.Job, where: j.id == ^dense.id), set: [inserted_at: start])

      :ok = type_save(ctx, "long 2")
      run_keyword_pass(note)

      [dense] = pending(EmbedNoteDense, note)
      assert secs_from_now(dense.scheduled_at) <= 60
      assert DateTime.compare(dense.scheduled_at, DateTime.add(start, 1_800, :second)) != :gt

      # Still editing (a save the keyword pass has not reached yet), but past
      # the ceiling: it embeds anyway, labelled a forced pass.
      :ok = type_save(ctx, "long 3")
      _ = drain_passes()
      assert :ok = run_dense(note, DateTime.add(start, 1_800, :second))
      assert [_ | _] = drain_embedded()
      assert [{:embedded, :max_wait}] = drain_passes()
    end

    test "a dense pass due while the note is still being edited waits", %{note: note} = ctx do
      :ok = type_save(ctx, "busy 1")
      run_keyword_pass(note)
      # A save whose keyword pass is still pending: the note is not quiet.
      :ok = type_save(ctx, "busy 2")

      assert {:snooze, secs} = run_dense(note, DateTime.add(DateTime.utc_now(), 301, :second))
      assert secs in 1..300
      assert drain_embedded() == []
    end

    test "a floor note's typed edit defers nothing and schedules no dense pass",
         %{note: note} = ctx do
      {:ok, {1, _}} =
        Repo.with_tenant(ctx.user.id, fn ->
          Repo.update_all(from(n in Engram.Notes.Note, where: n.id == ^note.id),
            set: [index_tier: "floor"]
          )
        end)

      :ok = type_save(ctx, "floored edit")
      run_keyword_pass(note)

      assert drain_embedded() == []
      # Floor is keyword-only by design: no dense pass can ever follow it.
      assert pending(EmbedNoteDense, note) == []
      assert [{:none, :edit}] = drain_passes()
    end

    test "delete during the settle window embeds nothing", %{note: note} = ctx do
      :ok = type_save(ctx, "doomed")
      run_keyword_pass(note)
      :ok = Notes.delete_note(ctx.user, ctx.vault, "Plan.md")

      result = run_dense(note)
      assert result == :ok or match?({:discard, _}, result)
      assert drain_embedded() == []
    end
  end

  # Engram#2655, by design: a title or heading rename re-embeds the chunks
  # under it. These pin that it is as cheap as it can be.
  describe "title renames" do
    defp titled(title, first),
      do: String.replace(content(first), "# Plan", "# #{title}", global: false)

    defp settle_dense(note), do: run_dense(note, DateTime.add(DateTime.utc_now(), 301, :second))

    defp capture_rename_embed do
      ref = :telemetry_test.attach_event_handlers(self(), [@rename_event])
      on_exit(fn -> :telemetry.detach(ref) end)
      ref
    end

    test "three renames in a row cost one Voyage call set, for the final title only",
         %{note: note} = ctx do
      for title <- ["Alpha", "Beta", "Gamma"] do
        :ok = save_content(ctx, titled(title, "draft 0"))
        run_keyword_pass(note)
      end

      assert drain_embedded() == []
      assert length(pending(EmbedNoteDense, note)) == 1

      assert :ok = settle_dense(note)
      assert [texts] = embed_calls()
      assert Enum.all?(texts, &(&1 =~ "Gamma"))
      refute Enum.any?(texts, &(&1 =~ "Alpha" or &1 =~ "Beta"))
    end

    test "a rename plus a body edit in the same window is one dense pass", %{note: note} = ctx do
      :ok = save_content(ctx, titled("Renamed", "draft 0"))
      run_keyword_pass(note)
      :ok = save_content(ctx, titled("Renamed", "edited body"))
      run_keyword_pass(note)
      _ = drain_passes()

      assert :ok = settle_dense(note)
      assert [_one_call] = embed_calls()
      assert [{:embedded, :settle}] = drain_passes()
      assert pending(EmbedNoteDense, note) == []
    end

    test "renaming back within the vector-cache window is free (cache TTL 24 h)",
         %{note: note} = ctx do
      :ok = save_content(ctx, titled("Other", "draft 0"))
      run_keyword_pass(note)
      assert :ok = settle_dense(note)
      assert [_paid] = embed_calls()

      :ok = save_content(ctx, content("draft 0"))
      run_keyword_pass(note)
      assert :ok = settle_dense(note)
      assert embed_calls() == []
    end

    test "a second note with the same text is served from the vector cache", %{
      user: user,
      vault: vault
    } do
      twin =
        Engram.Fixtures.insert_note!(user, vault, %{
          path: "Twin.md",
          content: content("draft 0")
        })

      assert :ok = perform_job(EmbedNote, %{note_id: twin.id, user_id: user.id})
      assert embed_calls() == []
    end

    test "rename-attributed demand is counted once per burst, not per save",
         %{note: note} = ctx do
      capture_rename_embed()

      for title <- ["Alpha", "Beta", "Gamma"] do
        :ok = save_content(ctx, titled(title, "draft 0"))
        run_keyword_pass(note)
      end

      assert_received {@rename_event, _, %{chunks: 2, tokens: tokens}, %{deferred: "true"}}
      assert tokens > 0
      refute_received {@rename_event, _, _, _}

      assert :ok = settle_dense(note)
      refute_received {@rename_event, _, _, _}
    end

    test "a body edit is not rename spend", %{note: note} = ctx do
      capture_rename_embed()
      :ok = save_content(ctx, content("edited body"))
      run_keyword_pass(note)
      assert :ok = settle_dense(note)
      refute_received {@rename_event, _, _, _}
    end

    test "an immediate (agent) rename counts its paid chunks", %{note: note} = ctx do
      capture_rename_embed()
      :ok = save_content(ctx, titled("Agent Title", "draft 0"), "mcp")
      run_keyword_pass(note)
      assert_received {@rename_event, _, %{chunks: 2}, %{deferred: "false"}}
    end

    # Text unchanged, fingerprint moved, for a reason other than a rename:
    # a model switch re-embeds every chunk, a floor pass embeds nothing.
    test "a model switch is not rename spend", ctx do
      prior = Application.get_env(:engram, :embed_model)

      on_exit(fn ->
        if prior,
          do: Application.put_env(:engram, :embed_model, prior),
          else: Application.delete_env(:engram, :embed_model)
      end)

      Application.put_env(:engram, :embed_model, "rename-test-switched-model")
      capture_rename_embed()
      :ok = save_content(ctx, content("agent body edit"), "mcp")
      run_keyword_pass(ctx.note)

      assert [_ | _] = drain_embedded()
      refute_received {@rename_event, _, _, _}
    end

    test "a keyword-only (floor) pass is not rename spend", ctx do
      capture_rename_embed()
      {:ok, note} = Notes.get_note(ctx.user, ctx.vault, "Plan.md")

      assert {:ok, _count, 0, false} =
               Engram.Indexing.index_note_with_usage(note, ctx.vault, ctx.user, dense: false)

      refute_received {@rename_event, _, _, _}
    end
  end

  test "config: 5 min settle and 30 min ceiling, env-overridable" do
    Application.delete_env(:engram, :embed_dense_settle_seconds)
    Application.delete_env(:engram, :embed_dense_max_wait_seconds)
    assert EmbedNoteDense.settle_seconds() == 300
    assert EmbedNoteDense.max_wait_seconds() == 1_800
  end
end
