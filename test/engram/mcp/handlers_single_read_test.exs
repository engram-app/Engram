defmodule Engram.MCP.HandlersSingleReadTest do
  # Not async: QueryRecorder's telemetry handler is global.
  use EngramWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Engram.Notes.CrdtBridge
  alias Engram.Notes.CrdtRegistry
  alias Engram.QueryRecorder
  alias Yex.Sync.SharedDoc

  setup %{conn: conn} do
    EngramWeb.RateLimiter.reset_buckets!()
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Single Read", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)

    {:ok, _} =
      Engram.Notes.upsert_note(
        user,
        vault,
        %{"path" => "a.md", "content" => "# A\n\n## Body\n\nbody text\n", "mtime" => 1.0},
        actor: "api"
      )

    authed = put_req_header(conn, "authorization", "Bearer #{api_key}")
    %{conn: authed, user: user, vault: vault}
  end

  defp tool_ok!(conn) do
    assert conn.status == 200
    body = json_response(conn, 200)
    refute body["result"]["isError"], inspect(body)
    conn
  end

  # Counting tests below clear the request caches, then warm them with one
  # call of the same kind, then measure: the warm state of a long-lived node.

  defp selects(qs, source),
    do: Enum.filter(qs, &(&1.source == source and String.starts_with?(&1.sql, "SELECT")))

  # Optimistic read-modify-write: one unlocked read (the rebuild runs on it),
  # then one locked re-read right before the write. Nothing else reads the row.
  # The locked re-read is two statements (`Notes.one_locked/1`): the lock,
  # selecting no body, then the body from `note_bodies` under that lock, so
  # the body is never the pre-wait snapshot (LockedReadBodyTest).
  defp assert_single_read(qs) do
    report = QueryRecorder.format(qs)

    assert [unlocked, locked, body] = selects(qs, "notes"),
           "expected one unlocked read + one locked re-read (lock, then body):\n" <> report

    # `OF n0`: the notes row lock, not the vault-lock subquery's own clause.
    refute unlocked.sql =~ "FOR NO KEY UPDATE OF n0", report
    assert locked.sql =~ "FOR NO KEY UPDATE OF n0", report

    refute locked.sql =~ ~r/content_ciphertext|crdt_state_ciphertext/,
           "lock statement selects a body column:\n" <> report

    assert body.sql =~ ~s/"note_bodies"/, report
    refute body.sql =~ ~r/FOR (NO KEY )?UPDATE|FOR (KEY )?SHARE/, report

    mine = Enum.filter(qs, &(&1.pid == self()))

    assert Enum.find_index(mine, &(&1 == body)) == Enum.find_index(mine, &(&1 == locked)) + 1,
           "body read is not right after the lock:\n" <> report

    assert Enum.any?(QueryRecorder.transactions(qs), &(locked.sql in &1 and body.sql in &1)),
           "lock and body read are not in one transaction:\n" <> report

    assert length(selects(qs, "crdt_update_log")) <= 1, "tail read more than once:\n" <> report

    refute Enum.any?(qs, &(&1.sql =~ ~s/SELECT count(*) FROM "crdt_update_log"/)),
           "tail count(*) diagnostic still runs:\n" <> report
  end

  test "append reads the note once, then re-reads it locked", %{conn: conn} do
    Engram.DataCase.clear_request_caches()
    conn |> call_tool("append_to_note", %{"path" => "a.md", "text" => "warm"}) |> tool_ok!()

    {_, qs} =
      QueryRecorder.record(fn ->
        conn |> call_tool("append_to_note", %{"path" => "a.md", "text" => "more"}) |> tool_ok!()
      end)

    assert_single_read(qs)
  end

  for {mode, args} <- [
        {"replace_text", %{"find" => "body text", "replace" => "new text"}},
        {"replace_section", %{"heading" => "Body", "content" => "replaced"}},
        {"insert_section", %{"heading" => "Body", "content" => "inserted"}}
      ] do
    test "edit_note #{mode} reads the note once, then re-reads it locked", %{conn: conn} do
      Engram.DataCase.clear_request_caches()
      conn |> call_tool("append_to_note", %{"path" => "a.md", "text" => "warm"}) |> tool_ok!()
      args = Map.merge(%{"path" => "a.md", "mode" => unquote(mode)}, unquote(Macro.escape(args)))

      {_, qs} = QueryRecorder.record(fn -> conn |> call_tool("edit_note", args) |> tool_ok!() end)

      assert_single_read(qs)
    end
  end

  test "get_note_for_update refuses to run outside a tenant transaction", ctx do
    assert_raise ArgumentError, fn ->
      Engram.Notes.get_note_for_update(ctx.user, ctx.vault, "a.md")
    end

    assert {:ok, %{path: "a.md"}} =
             Engram.Repo.with_tenant!(ctx.user.id, fn ->
               Engram.Notes.get_note_for_update(ctx.user, ctx.vault, "a.md")
             end)
  end

  test "append to a missing note still creates it", %{conn: conn, user: user, vault: vault} do
    conn |> call_tool("append_to_note", %{"path" => "new.md", "text" => "fresh"}) |> tool_ok!()

    {:ok, note} = Engram.Notes.get_note(user, vault, "new.md")
    assert note.content == "# new\n\nfresh"
  end

  test "fanout does not re-read the note", %{conn: conn, user: user, vault: vault} do
    Engram.DataCase.clear_request_caches()

    conn
    |> call_tool("write_note", %{
      "path" => "a.md",
      "content" => "# A\n\nwarm\n",
      "base_hash" => hash_of(user, "# A\n\n## Body\n\nbody text\n")
    })
    |> tool_ok!()

    EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

    # Replacing needs the hash of what it replaces (#2480), taken up front.
    base = hash_of(user, "# A\n\nwarm\n")

    {_, qs} =
      QueryRecorder.record(fn ->
        conn
        |> call_tool("write_note", %{
          "path" => "a.md",
          "content" => "# A\n\nfanned\n",
          "base_hash" => base
        })
        |> tool_ok!()
      end)

    write = Enum.find_index(qs, &(&1.source == "notes" and String.starts_with?(&1.sql, "UPDATE")))
    assert write, QueryRecorder.format(qs)
    after_write = Enum.drop(qs, write + 1)
    report = QueryRecorder.format(qs)

    refute Enum.any?(after_write, &(&1.source == "users")), "users re-read:\n" <> report
    assert selects(after_write, "notes") == [], "notes re-read after the write:\n" <> report

    # The fanout still carries the committed state.
    assert_receive %Phoenix.Socket.Broadcast{
      event: "note_yjs_update",
      payload: %{"b64" => b64}
    }

    {:ok, doc} = CrdtBridge.doc_from_state(Base.decode64!(b64))
    assert CrdtBridge.project_doc(doc) =~ "fanned"
  end

  # A room on a.md that never checkpoints, with `edit` typed into it, so the
  # edit exists only in the tail. Killed at exit (no unbind checkpoint).
  defp type_into_room(user, vault, edit) do
    {:ok, note} = Engram.Notes.get_note(user, vault, "a.md")
    prev = Application.get_env(:engram, Engram.Notes.CrdtCheckpointTimer, [])

    Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer,
      settle_ms: 600_000,
      ceiling_ms: 600_000,
      eager_ms: 600_000
    )

    on_exit(fn -> Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer, prev) end)
    {:ok, room} = CrdtRegistry.ensure_started(user.id, vault.id, note.id)
    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)

    :ok =
      SharedDoc.update_doc(room, fn doc ->
        text = Yex.Doc.get_text(doc, CrdtBridge.text_name())
        CrdtBridge.diff_into_text(text, edit.(Yex.Text.to_string(text)))
      end)
  end

  defp text_of(user, vault, path) do
    {:ok, fresh} = Engram.Notes.get_note(user, vault, path)
    {:ok, text} = Engram.Notes.authoritative_content(user, fresh)
    text
  end

  defp count(text, part), do: length(String.split(text, part)) - 1

  # The append's rebuild runs on the tail-inclusive text, so the merge must not
  # treat the tail's edits as new inserts relative to the older snapshot.
  test "append keeps an unfolded tail edit exactly once", %{conn: conn, user: user, vault: vault} do
    type_into_room(user, vault, &(&1 <> "TAILEDIT\n"))

    conn |> call_tool("append_to_note", %{"path" => "a.md", "text" => "APPENDED"}) |> tool_ok!()

    text = text_of(user, vault, "a.md")
    assert count(text, "TAILEDIT") == 1, inspect(text)
    assert count(text, "APPENDED") == 1, inspect(text)
  end

  test "REST append keeps an unfolded tail edit exactly once", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    type_into_room(user, vault, &(&1 <> "TAILEDIT\n"))

    conn = post(conn, "/api/notes/append", %{path: "a.md", text: "APPENDED"})
    assert %{"created" => false} = json_response(conn, 200)

    text = text_of(user, vault, "a.md")
    assert count(text, "TAILEDIT") == 1, inspect(text)
    assert count(text, "APPENDED") == 1, inspect(text)
  end

  # The no-op shortcut compared the result with the FACADE hash, which lags an
  # un-checkpointed tail edit. Reverting that edit produces exactly the facade
  # text, so the write was skipped while the tool reported success.
  test "an edit that reverts an unfolded tail edit is written", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    type_into_room(user, vault, &(&1 <> "TAILEDIT\n"))

    conn
    |> call_tool("edit_note", %{
      "path" => "a.md",
      "mode" => "replace_text",
      "find" => "TAILEDIT\n",
      "replace" => ""
    })
    |> tool_ok!()

    text = text_of(user, vault, "a.md")
    assert count(text, "TAILEDIT") == 0, inspect(text)
  end

  # The snapshot and the tail must come from one statement. Read in two, a
  # checkpoint that folds the tail into a new snapshot and prunes it in
  # between gave the OLD snapshot with NO tail: the edit vanished.
  test "authoritative text survives a checkpoint between its reads", ctx do
    %{user: user, vault: vault} = ctx
    {:ok, stale} = Engram.Notes.get_note(user, vault, "a.md")
    {:ok, base} = CrdtBridge.doc_from_state(snapshot_of(user, stale))
    {:ok, sv} = Yex.encode_state_vector(base)
    Yex.Text.insert(Yex.Doc.get_text(base, CrdtBridge.text_name()), 0, "FOLDED-")
    {:ok, upd} = Yex.encode_state_as_update(base, sv)

    st = %{user_id: user.id, vault_id: vault.id, note_id: stale.id}
    _ = Engram.Notes.CrdtPersistence.update_v1(st, upd, stale.id, base)

    ids =
      Engram.Repo.with_tenant!(user.id, fn ->
        Engram.Repo.all(
          from(l in Engram.Notes.CrdtUpdateLog, where: l.note_id == ^stale.id, select: l.id)
        )
      end)

    :ok =
      Engram.Notes.CrdtCheckpoint.checkpoint(user.id, vault.id, stale.id, base, prune_ids: ids)

    :ok = Engram.Fixtures.cached_write_gates(ctx)
    {:ok, _} = Engram.Notes.authoritative_content(user, stale)

    {result, qs} =
      QueryRecorder.record(fn -> Engram.Notes.authoritative_content(user, stale) end)

    assert {:ok, text} = result
    assert text =~ "FOLDED-", text

    # One statement reads the snapshot and the tail: a re-read split in two
    # would leave the gap open again.
    report = QueryRecorder.format(qs)

    reads =
      Enum.reject(qs, &(&1.source in ~w(tenant_txn tenant_enter tenant_exit tenant_exit_sandbox)))

    # The other read places the note: no row stores a path, so its folder
    # chain is walked (`Location.chains/1`).
    assert [%{sql: sql}, %{source: "folder_up"}] = reads, report
    assert sql =~ ~s(FROM "notes") and sql =~ "crdt_update_log", report
  end

  defp snapshot_of(user, note) do
    {:ok, state} = Engram.Crypto.decrypt_crdt_state(note, user)
    state
  end

  # A row with no crdt_state whose bind seeded the full text into the tail, plus
  # an edit after it: the tail is the newer text, so a rebuild must start there.
  test "a legacy note's pending tail edits are part of its text", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    {:ok, note} = Engram.Notes.get_note(user, vault, "a.md")

    {:ok, doc} = CrdtBridge.doc_from_state(nil)
    :ok = CrdtBridge.ingest_plaintext(doc, note.content <> "TAILEDIT\n")
    {:ok, update} = Yex.encode_state_as_update(doc)
    {:ok, {ct, nonce}} = Engram.Crypto.encrypt_crdt_state(update, user, note.id)

    Engram.Repo.with_tenant!(user.id, fn ->
      Engram.Fixtures.write_note_body!(note.id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)

      Engram.Repo.insert_all(Engram.Notes.CrdtUpdateLog, [
        %{
          id: Ecto.UUID.generate(),
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct,
          update_nonce: nonce,
          inserted_at: DateTime.utc_now()
        }
      ])
    end)

    assert count(text_of(user, vault, "a.md"), "TAILEDIT") == 1

    conn |> call_tool("append_to_note", %{"path" => "a.md", "text" => "APPENDED"}) |> tool_ok!()

    text = text_of(user, vault, "a.md")
    assert count(text, "TAILEDIT") == 1, inspect(text)
    assert count(text, "APPENDED") == 1, inspect(text)
  end

  # -- Reads serve the authority, and write_note's base_hash guards it --

  # Lands `edit` as a tail row on top of `doc` (the note's snapshot plus any
  # tail landed before it), with no room and no checkpoint: exactly the window
  # between a user's keystrokes and their checkpoint. Returns the advanced doc.
  defp land_tail(user, vault, note_id, doc, edit) do
    {:ok, sv} = Yex.encode_state_vector(doc)
    text = Yex.Doc.get_text(doc, CrdtBridge.text_name())
    CrdtBridge.diff_into_text(text, edit.(Yex.Text.to_string(text)))
    {:ok, upd} = Yex.encode_state_as_update(doc, sv)
    st = %{user_id: user.id, vault_id: vault.id, note_id: note_id}
    _ = Engram.Notes.CrdtPersistence.update_v1(st, upd, note_id, doc)
    doc
  end

  defp base_doc(user, vault, path \\ "a.md") do
    {:ok, row} = Engram.Notes.get_note(user, vault, path)
    {:ok, doc} = CrdtBridge.doc_from_state(snapshot_of(user, row))
    {row.id, doc}
  end

  # Folds every tail row into the snapshot and prunes them, as the room's
  # debounced checkpoint does.
  defp checkpoint!(user, vault, note_id, doc) do
    ids =
      Engram.Repo.with_tenant!(user.id, fn ->
        Engram.Repo.all(
          from(l in Engram.Notes.CrdtUpdateLog, where: l.note_id == ^note_id, select: l.id)
        )
      end)

    :ok = Engram.Notes.CrdtCheckpoint.checkpoint(user.id, vault.id, note_id, doc, prune_ids: ids)
  end

  defp read_note(conn) do
    body =
      conn
      |> call_tool("read_notes", %{"paths" => ["a.md"], "format" => "both"})
      |> tool_ok!()
      |> json_response(200)

    [note] = body["result"]["structuredContent"]["notes"]
    {result_text(body), note}
  end

  defp result_text(%{"result" => %{"content" => blocks}}),
    do: Enum.map_join(blocks, " ", & &1["text"])

  defp hash_of(user, text) do
    {:ok, key} = Engram.Crypto.dek_content_hash_key(user)
    Engram.Crypto.hmac_content_hash(key, text)
  end

  test "read_notes and REST GET serve an unfolded tail edit", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    {id, doc} = base_doc(user, vault)
    land_tail(user, vault, id, doc, &(&1 <> "TAILEDIT\n"))

    {text, note} = read_note(conn)
    assert text =~ "TAILEDIT"
    assert note["content"] =~ "TAILEDIT"
    # The hash names exactly the text served, not the lagging row.
    assert note["content_hash"] == hash_of(user, note["content"])

    rest = conn |> get("/api/notes/a.md") |> json_response(200)
    assert rest["content"] =~ "TAILEDIT"
    assert rest["content_hash"] == hash_of(user, rest["content"])

    by_id = conn |> get("/api/notes/by-id/#{id}") |> json_response(200)
    assert by_id["content"] =~ "TAILEDIT"
  end

  test "a read with an empty tail serves the row without rebuilding the doc", ctx do
    %{conn: conn} = ctx
    ref = make_ref()
    test = self()

    :telemetry.attach(
      "read-rebuild-#{inspect(ref)}",
      [:engram, :notes, :read_rebuild],
      fn _, _, _, _ -> send(test, {:rebuilt, ref}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("read-rebuild-#{inspect(ref)}") end)

    {_text, note} = read_note(conn)
    assert note["content"] =~ "body text"
    refute_received {:rebuilt, ^ref}

    {id, doc} = base_doc(ctx.user, ctx.vault)
    land_tail(ctx.user, ctx.vault, id, doc, &(&1 <> "TAILEDIT\n"))
    read_note(conn)
    assert_received {:rebuilt, ^ref}
  end

  test "write_note with a stale base_hash conflicts and keeps the user's edit", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    {id, doc} = base_doc(user, vault)
    doc = land_tail(user, vault, id, doc, &(&1 <> "TAILEDIT\n"))
    {_text, note} = read_note(conn)

    # The user keeps typing after the agent read, then a checkpoint folds it.
    doc = land_tail(user, vault, id, doc, &(&1 <> "USEREDIT\n"))
    checkpoint!(user, vault, id, doc)

    conn =
      call_tool(conn, "write_note", %{
        "path" => "a.md",
        "content" => note["content"] <> "AGENT\n",
        "base_hash" => note["content_hash"]
      })

    body = json_response(conn, 200)
    assert body["result"]["isError"], inspect(body)
    assert result_text(body) =~ "read_notes"
    assert body["result"]["_meta"]["engram.page/error_code"] == "version_conflict"

    text = text_of(user, vault, "a.md")
    assert count(text, "USEREDIT") == 1, inspect(text)
    assert count(text, "AGENT") == 0, inspect(text)
  end

  test "a section read hands back no hash, so a section cannot authorize a whole-note write",
       ctx do
    body =
      ctx.conn
      |> call_tool("read_notes", %{"paths" => ["a.md"], "section" => "Body", "format" => "both"})
      |> tool_ok!()
      |> json_response(200)

    [note] = body["result"]["structuredContent"]["notes"]
    assert note["content"] =~ "body text"
    refute note["content"] =~ "# A"
    # The hash names the whole note; returning it beside a section would let
    # write_note(section, base_hash) pass the guard and truncate the note.
    assert note["content_hash"] == nil
    refute result_text(body) =~ "Content hash"
  end

  test "an outline read hands back no hash either", ctx do
    body =
      ctx.conn
      |> call_tool("read_notes", %{"paths" => ["a.md"], "outline" => true, "format" => "both"})
      |> tool_ok!()
      |> json_response(200)

    [note] = body["result"]["structuredContent"]["notes"]
    assert [_ | _] = note["outline"]
    assert note["content_hash"] == nil
    refute result_text(body) =~ "Content hash"
  end

  defp put_note(user, vault, path, content) do
    {:ok, _} =
      Engram.Notes.upsert_note(
        user,
        vault,
        %{"path" => path, "content" => content, "mtime" => 1.0},
        actor: "api"
      )
  end

  # begin, enter, the moved-folder probe (`Location.named?/2`), the notes,
  # their folder chains (no row stores a path), commit: the tails ride in the
  # notes statement.
  test "a batch read serves each tailed note's current text in the same 6 statements", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    :ok = Engram.Fixtures.cached_write_gates(ctx)
    put_note(user, vault, "b.md", "# B\n\nbee\n")

    for path <- ["a.md", "b.md"] do
      {id, doc} = base_doc(user, vault, path)
      land_tail(user, vault, id, doc, &(&1 <> "TAIL-#{path}\n"))
    end

    Engram.DataCase.clear_request_caches()
    args = %{"paths" => ["a.md", "b.md"], "format" => "both"}
    call = fn -> call_tool(conn, "read_notes", args) |> tool_ok!() end
    call.()
    {conn2, qs} = QueryRecorder.record(call)

    notes = json_response(conn2, 200)["result"]["structuredContent"]["notes"]
    assert length(notes) == 2

    for n <- notes do
      assert n["content"] =~ "TAIL-#{n["path"]}", inspect(n)
      assert n["content_hash"] == hash_of(user, n["content"])
    end

    qs = Enum.reject(qs, &(&1.source == "tenant_exit_sandbox"))
    assert length(qs) == 6, QueryRecorder.format(qs)
  end

  test "a note past the byte budget still serves its tail via the greedy pass", ctx do
    %{user: user, vault: vault} = ctx
    put_note(user, vault, "c.md", "# C\n\nsee\n")
    # Incompressible, so its stored size dwarfs the budget.
    big = Base.encode64(:crypto.strong_rand_bytes(3_000))
    put_note(user, vault, "big.md", "# Big\n\n" <> big)

    for path <- ["a.md", "c.md"] do
      {id, doc} = base_doc(user, vault, path)
      land_tail(user, vault, id, doc, &(&1 <> "TAIL-#{path}\n"))
    end

    # a ships (first always does); big is cut; c fits what is left, so it is
    # read by the greedy pass (past_the_cut), not the first statement.
    [{_, fa}, {_, fbig}, {_, fc}] =
      Engram.Notes.get_notes_within(user, vault, ["a.md", "big.md", "c.md"], 1_500)

    assert fbig.() == :over_budget

    for {fetch, path} <- [{fa, "a.md"}, {fc, "c.md"}] do
      note = fetch.()
      assert note.content =~ "TAIL-#{path}", inspect(note.content)
      assert note.content_hash == hash_of(user, note.content)
    end
  end

  # #2480 review: REST checked base_hash against the stored row, not the text
  # GET serves. A script whose GET included a live (un-checkpointed) edit got
  # a false 409, and the 409's row hash, which never saw the edit, passed.
  test "REST POST with the GET hash writes while a live edit sits in the tail", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    {id, doc} = base_doc(user, vault)
    land_tail(user, vault, id, doc, &(&1 <> "LIVEEDIT\n"))

    got = conn |> get("/api/notes/a.md") |> json_response(200)
    assert got["content"] =~ "LIVEEDIT"

    conn
    |> post("/api/notes", %{
      path: "a.md",
      content: got["content"] <> "SCRIPT\n",
      mtime: 2.0,
      base_hash: got["content_hash"]
    })
    |> json_response(200)

    text = text_of(user, vault, "a.md")
    assert count(text, "LIVEEDIT") == 1, inspect(text)
    assert count(text, "SCRIPT") == 1, inspect(text)
  end

  # Review round 3: a 409 on a tailed note rebuilt the served view three times
  # (base check, retry check, conflict body). It is built once per write now.
  test "a REST 409 on a tailed note builds the served view once", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    {id, doc} = base_doc(user, vault)
    land_tail(user, vault, id, doc, &(&1 <> "LIVEEDIT\n"))
    ref = make_ref()
    test = self()

    :telemetry.attach(
      "409-rebuild-#{inspect(ref)}",
      [:engram, :notes, :read_rebuild],
      fn _, _, _, _ -> send(test, {:rebuilt, ref}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("409-rebuild-#{inspect(ref)}") end)

    conn
    |> post("/api/notes", %{path: "a.md", content: "x\n", mtime: 2.0, base_hash: "deadbeef"})
    |> json_response(409)

    assert_received {:rebuilt, ^ref}
    refute_received {:rebuilt, ^ref}
  end

  test "REST 409 hands back the GET view, whose hash then writes", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    {_text, before} = read_note(conn)
    {id, doc} = base_doc(user, vault)
    land_tail(user, vault, id, doc, &(&1 <> "LIVEEDIT\n"))

    stale =
      conn
      |> post("/api/notes", %{
        path: "a.md",
        content: "# A\n\nscript\n",
        mtime: 2.0,
        base_hash: before["content_hash"]
      })
      |> json_response(409)

    got = conn |> get("/api/notes/a.md") |> json_response(200)
    assert stale["server_note"]["content"] =~ "LIVEEDIT"
    assert stale["server_note"]["content_hash"] == got["content_hash"]

    # Missing base: same 409 body.
    missing =
      conn
      |> post("/api/notes", %{path: "a.md", content: "x\n", mtime: 2.0})
      |> json_response(409)

    assert missing["server_note"]["content_hash"] == got["content_hash"]
    assert count(text_of(user, vault, "a.md"), "LIVEEDIT") == 1
  end

  # #2541, e2e test_84: a plugin's write to the note lands between a script's
  # GET and its POST. The GET's hash no longer names what a reader is served,
  # so the 409 is the right answer; replacing the note would erase that write.
  # Same shape as the CI failure: the row did not move (version, mtime), the
  # 409 serves the plugin's text from the tail. The re-read's hash then writes.
  # A checkpoint landing mid-check is pinned in RestWriteInterleaveTest.
  test "REST POST 409s when a plugin write lands between its GET and POST", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    read = conn |> get("/api/notes/a.md") |> json_response(200)

    {id, doc} = base_doc(user, vault)
    land_tail(user, vault, id, doc, fn _ -> "# A\n\nplugin-content\n" end)

    stale =
      conn
      |> post("/api/notes", %{
        path: "a.md",
        content: "# A\n\nfollowup\n",
        mtime: 2.0,
        base_hash: read["content_hash"]
      })
      |> json_response(409)

    assert stale["server_note"]["content"] == "# A\n\nplugin-content\n"
    assert stale["server_note"]["version"] == read["version"]
    assert stale["server_note"]["mtime"] == read["mtime"]
    refute stale["server_note"]["content_hash"] == read["content_hash"]

    reread = conn |> get("/api/notes/a.md") |> json_response(200)
    assert reread["content"] == "# A\n\nplugin-content\n"
    assert reread["content_hash"] == stale["server_note"]["content_hash"]

    conn
    |> post("/api/notes", %{
      path: "a.md",
      content: "# A\n\nfollowup\n",
      mtime: 3.0,
      base_hash: reread["content_hash"]
    })
    |> json_response(200)

    assert text_of(user, vault, "a.md") == "# A\n\nfollowup\n"
  end

  test "a stale-base refusal logs the three hashes and the read source", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    read = conn |> get("/api/notes/a.md") |> json_response(200)
    {id, doc} = base_doc(user, vault)
    land_tail(user, vault, id, doc, &(&1 <> "LIVEEDIT\n"))

    {stale, log} =
      ExUnit.CaptureLog.with_log(fn ->
        conn
        |> post("/api/notes", %{
          path: "a.md",
          content: "x\n",
          mtime: 2.0,
          base_hash: read["content_hash"]
        })
        |> json_response(409)
      end)

    assert log =~ "note_stale_base_rejected"
    assert log =~ "base_hash=#{String.slice(read["content_hash"], 0, 16)}"
    assert log =~ "stored_hash=#{String.slice(read["content_hash"], 0, 16)}"
    assert log =~ "served_hash=#{String.slice(stale["server_note"]["content_hash"], 0, 16)}"
    assert log =~ "read_source=crdt_tail"
  end

  # A client's base_hash is untrusted and can be anything, even note text.
  test "a stale-base refusal never logs a base_hash that is not a hash", ctx do
    secret = "abcdef0123456789 secret note text"

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        ctx.conn
        |> post("/api/notes", %{path: "a.md", content: "x\n", mtime: 2.0, base_hash: secret})
        |> json_response(409)
      end)

    assert log =~ "base_hash=not_a_hash"
    refute log =~ "abcdef0123456789"
    refute log =~ "secret note text"

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        ctx.conn
        |> post("/api/notes", %{path: "a.md", content: "x\n", mtime: 2.0, base_hash: "my secret"})
        |> json_response(409)
      end)

    assert log =~ "base_hash=not_a_hash"
    refute log =~ "my secret"
  end

  # #2480 review round 2: GET serves the ROW, not the tail projection, for a
  # non-markdown path and for a projection current_note/3 distrusts (a tail
  # that empties a non-empty note). The base check hashed the projection, so
  # the GET hash never matched and re-read-and-retry 409ed forever.
  # (A .canvas is not markdown, so it keeps main's behaviour: #2497.)
  for {name, path} <- [{"a tail that empties the note", "a.md"}] do
    test "REST POST with the GET hash writes over #{name}", ctx do
      %{conn: conn, user: user, vault: vault} = ctx
      path = unquote(path)
      {id, doc} = base_doc(user, vault, path)
      land_tail(user, vault, id, doc, fn _ -> "" end)

      got = conn |> get("/api/notes/#{path}") |> json_response(200)

      conn
      |> post("/api/notes", %{
        path: path,
        content: "replaced by script",
        mtime: 2.0,
        base_hash: got["content_hash"]
      })
      |> json_response(200)
    end

    test "MCP write_note with the read_notes hash writes over #{name}", ctx do
      %{conn: conn, user: user, vault: vault} = ctx
      path = unquote(path)
      {id, doc} = base_doc(user, vault, path)
      land_tail(user, vault, id, doc, fn _ -> "" end)

      [note] =
        conn
        |> call_tool("read_notes", %{"paths" => [path], "format" => "both"})
        |> tool_ok!()
        |> json_response(200)
        |> get_in(["result", "structuredContent", "notes"])

      conn
      |> call_tool("write_note", %{
        "path" => path,
        "content" => "replaced by agent",
        "base_hash" => note["content_hash"]
      })
      |> tool_ok!()
    end
  end

  test "write_note with a fresh base_hash writes across a checkpoint of the same text", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    {id, doc} = base_doc(user, vault)
    doc = land_tail(user, vault, id, doc, &(&1 <> "TAILEDIT\n"))
    {_text, note} = read_note(conn)

    checkpoint!(user, vault, id, doc)

    conn
    |> call_tool("write_note", %{
      "path" => "a.md",
      "content" => note["content"] <> "AGENT\n",
      "base_hash" => note["content_hash"]
    })
    |> tool_ok!()

    text = text_of(user, vault, "a.md")
    assert count(text, "TAILEDIT") == 1, inspect(text)
    assert count(text, "AGENT") == 1, inspect(text)
  end

  test "write_note with a base_hash for a note that is gone conflicts", ctx do
    %{conn: conn} = ctx

    body =
      conn
      |> call_tool("write_note", %{"path" => "gone.md", "content" => "x", "base_hash" => "abc"})
      |> json_response(200)

    assert body["result"]["isError"], inspect(body)
    assert body["result"]["_meta"]["engram.page/error_code"] == "version_conflict"
  end

  # #2480: a blind replace from a stale read silently reverted another
  # client's edit, so replacing an existing note now needs a base_hash.
  test "write_note without base_hash refuses to replace an existing note", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    before = text_of(user, vault, "a.md")

    body =
      conn
      |> call_tool("write_note", %{"path" => "a.md", "content" => "# A\n\nreplaced\n"})
      |> json_response(200)

    assert body["result"]["isError"], inspect(body)
    assert result_text(body) =~ "read_notes"
    assert body["result"]["_meta"]["engram.page/error_code"] == "version_conflict"
    assert text_of(user, vault, "a.md") == before
  end
end

defmodule Engram.MCP.HandlersSingleReadConcurrencyTest do
  @moduledoc """
  Concurrent MCP writes to one note on REAL connections. The sandbox runs every
  process on one connection, so it serializes whole transactions and can never
  show a lost update or a lock-order deadlock (see `Engram.CheckpointInterleave`).
  `:auto` gives every process, the room and its checkpoint timer included, its
  own pooled connection. Rows really commit, hence `cleanup/1`.
  """
  use ExUnit.Case, async: false

  import Engram.Factory
  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{CheckpointInterleave, Crypto, Notes, Repo}
  alias Engram.MCP.Tools
  alias Engram.Notes.{CrdtBridge, CrdtRegistry}
  alias EngramWeb.McpController
  alias Yex.Sync.SharedDoc

  @writers 6

  setup do
    :ok = Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)

    user_id = Ecto.UUID.generate()
    on_exit(fn -> CheckpointInterleave.cleanup(user_id) end)

    user =
      insert(:user,
        id: user_id,
        email: "single-read-#{System.unique_integer([:positive])}-#{System.os_time()}@test.com"
      )

    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Concurrent", Ecto.UUID.generate())

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "c.md", "content" => "# C\n\nbase\n"},
        actor: "api"
      )

    {:ok, tool} = Tools.get("append_to_note")
    %{user: user, vault: vault, note: note, tool: tool}
  end

  defp append_task(tool, user, vault, text, path \\ "c.md") do
    Task.async(fn ->
      McpController.run_tool_handler(tool, user, vault, %{"path" => path, "text" => text})
    end)
  end

  defp current_text(user, vault, path \\ "c.md") do
    {:ok, note} = Notes.get_note(user, vault, path)
    {:ok, text} = Notes.authoritative_content(user, note)
    text
  end

  # Waits until some backend of this database is blocked on a lock (not a
  # sleep: a test that releases before the waiter got there proves nothing).
  defp await_lock_wait do
    assert eventually(fn ->
             %{rows: [[n]]} =
               Repo.query!(
                 "SELECT count(*) FROM pg_stat_activity " <>
                   "WHERE datname = current_database() AND wait_event_type = 'Lock'",
                 []
               )

             n > 0
           end),
           "no backend ever waited on a lock"
  end

  # An MCP-shaped read-modify-write in its own request transaction whose rebuild
  # parks on its FIRST call until released, reporting every text it saw.
  defp parked_rmw(user, vault, path, suffix) do
    test = self()
    calls = :counters.new(1, [:atomics])

    Task.async(fn ->
      Repo.with_tenant!(user.id, fn ->
        Engram.MCP.Handlers.rmw_upsert(user, vault, path, fn current ->
          send(test, {:rebuild_saw, current})
          :counters.add(calls, 1, 1)

          if :counters.get(calls, 1) == 1 do
            send(test, {:rebuild_parked, self()})
            assert_receive :release_rebuild, 15_000
          end

          current <> suffix
        end)
      end)
    end)
  end

  defp eventually(fun, attempts \\ 100) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(50) && eventually(fun, attempts - 1)
    end
  end

  defp assert_all_ok(results) do
    for {result, status, _} <- results do
      assert status == :ok, inspect(result)
    end
  end

  test "concurrent appends both land", %{user: user, vault: vault, tool: tool} do
    results =
      1..@writers
      |> Enum.map(&append_task(tool, user, vault, "LINE-#{&1}"))
      |> Task.await_many(30_000)

    assert_all_ok(results)
    text = current_text(user, vault)
    for i <- 1..@writers, do: assert(text =~ "LINE-#{i}", text)
  end

  # Every other note writer (REST upsert, checkpoint, delete) takes the vault's
  # seq lock and then the note row: next_seq!, then UPDATE notes. A locked read
  # that took the note first would deadlock with them: Postgres aborts one side
  # after deadlock_timeout. The append parks holding its locks while a REST
  # write runs into them, then both must finish.
  test "a locked append and a REST write of the note do not deadlock", ctx do
    %{user: user, vault: vault, tool: tool} = ctx
    on_exit(CheckpointInterleave.arm(:after_note_read))

    append = append_task(tool, user, vault, "LINE-1")
    parked = CheckpointInterleave.await_parked(:after_note_read, append.pid)

    rest =
      Task.async(fn ->
        Notes.upsert_note(user, vault, %{"path" => "c.md", "content" => "# C\n\nrest\n"},
          actor: "api"
        )
      end)

    await_lock_wait()
    CheckpointInterleave.release(:after_note_read, parked)

    assert_all_ok([Task.await(append, 30_000)])
    assert {:ok, _} = Task.await(rest, 30_000)
  end

  # The losing delete read the note live (unlocked), then waited on the
  # winner's vault seq lock; its tombstone UPDATE then matches no live row. It
  # must report :absent and enqueue / announce nothing.
  test "a delete that loses to a concurrent delete reports :absent", %{
    user: user,
    vault: vault,
    note: note
  } do
    test = self()

    winner =
      Task.async(fn ->
        Repo.with_tenant!(user.id, fn ->
          result = Notes.delete_note_reporting(user, vault, "c.md")
          send(test, :winner_deleted)
          assert_receive :commit, 15_000
          result
        end)
      end)

    assert_receive :winner_deleted, 15_000
    loser = Task.async(fn -> Notes.delete_note_reporting(user, vault, "c.md") end)
    await_lock_wait()
    send(winner.pid, :commit)

    assert Task.await(winner, 30_000) == :deleted
    assert Task.await(loser, 30_000) == :absent

    jobs =
      Repo.all(
        from(j in Oban.Job,
          where: fragment("? ->> 'note_id' = ?", j.args, ^note.id),
          where: j.worker == "Engram.Workers.DeleteNoteIndex"
        )
      )

    assert length(jobs) == 1
  end

  test "concurrent appends to a missing note all land", %{user: user, vault: vault, tool: tool} do
    results =
      1..@writers
      |> Enum.map(&append_task(tool, user, vault, "LINE-#{&1}", "missing.md"))
      |> Task.await_many(30_000)

    assert_all_ok(results)
    text = current_text(user, vault, "missing.md")
    for i <- 1..@writers, do: assert(text =~ "LINE-#{i}", text)
  end

  # The rebuild (a section parse can take up to 20 s) runs before any lock, so
  # it does not hold the vault's seq lock against every other writer.
  test "a slow rebuild on one note does not block a write to another note", ctx do
    %{user: user, vault: vault} = ctx

    {:ok, _} =
      Notes.upsert_note(user, vault, %{"path" => "other.md", "content" => "x"}, actor: "api")

    slow = parked_rmw(user, vault, "c.md", "SLOW\n")
    assert_receive {:rebuild_parked, parked}, 15_000

    other =
      Task.async(fn ->
        Notes.upsert_note(user, vault, %{"path" => "other.md", "content" => "y"}, actor: "api")
      end)

    assert {:ok, {:ok, _}} = Task.yield(other, 5_000),
           "a write to another note waited on the slow rebuild"

    send(parked, :release_rebuild)
    assert {:ok, _} = Task.await(slow, 30_000)
    assert current_text(user, vault) =~ "SLOW"
  end

  # A write that commits while the rebuild runs: the optimistic write must not
  # land over it, and the recompute under the lock must see it.
  test "the rebuild sees the current text after a concurrent write", ctx do
    %{user: user, vault: vault, tool: tool} = ctx

    slow = parked_rmw(user, vault, "c.md", "SLOW\n")
    assert_receive {:rebuild_saw, first}, 15_000
    assert_receive {:rebuild_parked, parked}, 15_000
    refute first =~ "FAST"

    assert_all_ok([Task.await(append_task(tool, user, vault, "FAST"), 30_000)])

    send(parked, :release_rebuild)
    assert {:ok, _} = Task.await(slow, 30_000)

    assert_receive {:rebuild_saw, second}, 1_000
    assert second =~ "FAST"
    text = current_text(user, vault)
    assert text =~ "FAST" and text =~ "SLOW", text
  end

  # A legacy row (no crdt_state) whose tail is empty at the read: a room that
  # binds and gets the client's seed plus a keystroke while the rebuild runs
  # puts both in the tail. Diffing the rebuilt text (which lacks the keystroke)
  # into that tail would delete the keystroke, so the write must recompute.
  test "a keystroke on a legacy note during the rebuild survives", ctx do
    %{user: user, vault: vault, note: note} = ctx

    prev = Application.get_env(:engram, Engram.Notes.CrdtCheckpointTimer, [])

    Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer,
      settle_ms: 600_000,
      ceiling_ms: 600_000,
      eager_ms: 600_000
    )

    on_exit(fn -> Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer, prev) end)

    Repo.with_tenant!(user.id, fn ->
      Engram.Fixtures.write_note_body!(note.id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)
    end)

    slow = parked_rmw(user, vault, "c.md", "APPENDED\n")
    assert_receive {:rebuild_parked, parked}, 15_000

    {:ok, room} = CrdtRegistry.ensure_started(user.id, vault.id, note.id)
    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)

    # The client's seed of the facade text, then a keystroke on it.
    :ok =
      SharedDoc.update_doc(room, fn doc ->
        CrdtBridge.ingest_plaintext(doc, "# C\n\nbase\n")
      end)

    :ok =
      SharedDoc.update_doc(room, fn doc ->
        doc |> Yex.Doc.get_text(CrdtBridge.text_name()) |> Yex.Text.insert(0, "KEY-")
      end)

    # Both update_v1 appends are in the room's mailbox ahead of this call.
    _ = :sys.get_state(room)

    send(parked, :release_rebuild)
    assert {:ok, _} = Task.await(slow, 30_000)

    text = current_text(user, vault)
    assert text =~ "KEY-", text
    assert text =~ "APPENDED", text
    assert length(String.split(text, "base")) == 2, text
  end

  # The same keystroke landing AFTER the rebuild's replay but before its row
  # lock. Tail appends do not touch the notes row, so the row-state compare
  # cannot see them; the lock read must refuse a tail that is no longer empty.
  test "a keystroke on a legacy note after the rebuild's replay survives", ctx do
    %{user: user, vault: vault, note: note} = ctx

    prev = Application.get_env(:engram, Engram.Notes.CrdtCheckpointTimer, [])

    Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer,
      settle_ms: 600_000,
      ceiling_ms: 600_000,
      eager_ms: 600_000
    )

    on_exit(fn -> Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer, prev) end)

    Repo.with_tenant!(user.id, fn ->
      Engram.Fixtures.write_note_body!(note.id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)
    end)

    on_exit(CheckpointInterleave.arm(:before_expected_lock))

    task =
      Task.async(fn ->
        Repo.with_tenant!(user.id, fn ->
          Engram.MCP.Handlers.rmw_upsert(user, vault, "c.md", &(&1 <> "APPENDED\n"))
        end)
      end)

    parked = CheckpointInterleave.await_parked(:before_expected_lock, task.pid)

    {:ok, room} = CrdtRegistry.ensure_started(user.id, vault.id, note.id)
    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)

    :ok =
      SharedDoc.update_doc(room, fn doc ->
        CrdtBridge.ingest_plaintext(doc, "# C\n\nbase\n")
      end)

    :ok =
      SharedDoc.update_doc(room, fn doc ->
        doc |> Yex.Doc.get_text(CrdtBridge.text_name()) |> Yex.Text.insert(0, "KEY-")
      end)

    _ = :sys.get_state(room)

    CheckpointInterleave.release(:before_expected_lock, parked)
    assert {:ok, _} = Task.await(task, 30_000)

    text = current_text(user, vault)
    assert text =~ "KEY-", text
    assert text =~ "APPENDED", text
    assert length(String.split(text, "base")) == 2, text
  end

  # REST POST /api/notes/append had no guard at all: a concurrent append
  # committing between its read and write was erased by the merge.
  test "concurrent REST appends all land", %{user: user, vault: vault} do
    for i <- 1..@writers do
      Task.async(fn ->
        Phoenix.ConnTest.build_conn()
        |> Plug.Conn.assign(:current_user, user)
        |> Plug.Conn.assign(:current_vault, vault)
        |> EngramWeb.NotesController.append(%{"path" => "c.md", "text" => "REST-#{i}"})
      end)
    end
    |> Task.await_many(30_000)
    |> Enum.each(&assert(&1.status == 200, &1.resp_body))

    text = current_text(user, vault)
    for i <- 1..@writers, do: assert(text =~ "REST-#{i}", text)
  end

  test "concurrent appends land with a live room typing on the note", ctx do
    %{user: user, vault: vault, note: note, tool: tool} = ctx

    prev = Application.get_env(:engram, Engram.Notes.CrdtCheckpointTimer, [])

    # No checkpoint ticks: a tick that commits just before cleanup enqueues
    # its Oban jobs just after it, and those committed rows break every later
    # suite that asserts on the queue. The race under test is the room's own
    # tail append (UPDATE notes SET crdt_head) against the locked row.
    Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer,
      settle_ms: 600_000,
      ceiling_ms: 600_000,
      eager_ms: 600_000
    )

    on_exit(fn -> Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer, prev) end)

    {:ok, room} = CrdtRegistry.ensure_started(user.id, vault.id, note.id)
    # Killed, so no unbind checkpoint runs either. Runs before cleanup (on_exit
    # callbacks run in reverse order).
    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)

    typist =
      Task.async(fn ->
        for i <- 1..@writers do
          :ok =
            SharedDoc.update_doc(room, fn doc ->
              doc
              |> Yex.Doc.get_text(CrdtBridge.text_name())
              |> Yex.Text.insert(0, "TYPED-#{i}\n")
            end)

          Process.sleep(5)
        end
      end)

    appends = Enum.map(1..@writers, &append_task(tool, user, vault, "LINE-#{&1}"))

    assert_all_ok(Task.await_many(appends, 30_000))
    Task.await(typist, 30_000)

    expected = Enum.flat_map(1..@writers, &["LINE-#{&1}", "TYPED-#{&1}"])

    assert eventually(fn ->
             text = current_text(user, vault)
             Enum.all?(expected, &String.contains?(text, &1))
           end),
           current_text(user, vault)
  end
end
