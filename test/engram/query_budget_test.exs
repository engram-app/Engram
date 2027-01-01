defmodule Engram.QueryBudgetTest do
  # Not async: telemetry handler is global and counts every process's queries.
  use EngramWeb.ConnCase, async: false

  import Phoenix.ChannelTest,
    only: [subscribe_and_join: 4, socket: 3, assert_reply: 4, assert_push: 3, close: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Notes.CrdtBridge
  alias Engram.QueryRecorder

  # Path => max queries with a warm cache. Lowered by Tasks 5-8 toward the
  # spec §7 targets; Task 10 asserts the final numbers. Non-GET paths (MCP is
  # always POST) carry +1 since the Task 5 fix round: RotationLockCheck
  # re-reads the rotation lock from the DB for writes, because the request's
  # user now comes from the :user cache. Task 6: each MCP tool call runs in ONE
  # tenant transaction, so the tool's separate with_tenant blocks merge (4 each)
  # and Oban's own begin/commit pairs nest into it. Task 7: MCP read-modify-
  # writes read the note once (locked) and replay the tail once; the tail's
  # count(*) diagnostic and deliver-out's users + notes re-read are gone.
  # Fix round 1: read-modify-writes are optimistic (unlocked read, locked
  # re-read before the write: +1), and REST append runs in one transaction.
  # Task 7b fix round: the read-modify-writes read the note and its tail in
  # one statement (-1).
  # Task 8: OriginStats.record is an ETS counter bumped in memory and flushed
  # by a timer (-1 on every MCP tools/call: the per-call upsert is gone).
  # Task 10a: a top-level with_tenant is 3 round trips, not 4 (BEGIN,
  # tenant_enter, COMMIT; the COMMIT resets tenant + role, so tenant_exit is
  # gone). Every path drops by its number of tenant transactions.
  # Task 10b: note_json's links read uses the request's (cached) user, not a
  # fresh users row (-1 on every REST path that renders a note). GET, upsert
  # and append run their DB work and note_json's links read in ONE tenant
  # transaction, so upsert's job inserts nest in it instead of each opening
  # its own (update -9, create -10, append -3, GET -3). The manifest's
  # change_seq read and GET folders' two reads share one transaction (-3).
  # delete_note finds and tombstones the note in one transaction (REST -3)
  # and reports whether it existed, so MCP no longer probes first (-1).
  # EmbedNote's max-wait clamp reads the burst start off the job Oban's
  # unique check returns, not a SELECT of its own (-1 per content write).
  # A read-only MCP tool trusts the cached user's rotation lock, as a GET
  # does (-1). Bootstrap answers from caches: the onboarding profile off the
  # cached user, the vault count off the cached vault list, and new caches for
  # onboarding actions, the live note count and vault content counts (-18).
  # DELETE and rename now warm up with a delete / rename of another note, so
  # the per-user plan-limit lookup they make is warm as in prod (-1 each: a
  # measurement fix, no code change). Task 10b fix round 1: bootstrap runs
  # its DB work in one tenant block (cold 29 -> 20, warm 0 -> 3: the block
  # opens even when every loader hits).
  # DB wave 2: a REST write and a checkpoint read the rotation lock in their
  # own tenant_enter (RotationGate.gated/1), not in a query before it (-1
  # each; MCP keeps the up-front read). The "rotation lock" lines below are
  # now that tenant_enter.
  # Wave 3 migrate-data (note_bodies reads): read_notes reads every path in
  # ONE statement (`Notes.get_notes_within/4`; it was one per path); a
  # revision write touches the open version in ONE statement (a CTE that
  # also returns it; it was a read, then the touch: -1 on every content write
  # with history on); room open reads ownership and the announce's path in
  # one narrow transaction (-4); a catch-up page carries its byte budget in
  # the page query (the size probe's transaction is gone, -4) and a resolve
  # chunk with nothing to refresh sends no refresh query (-1).
  # Lock discipline: REST append and MCP section edits read (and rebuild)
  # outside the write transaction (+6 / +3), trading round trips for no
  # connection held across the merge or parse.
  # R8 release N (stop storing each body twice): every write of a notes body
  # column brings `note_bodies` in step itself (`NoteBody.sync!/3`, +1 on
  # every write; a no-op while the trigger is live, the only writer once it
  # is dropped), and a row-locked read takes its body from `note_bodies` in a
  # fresh statement after the lock (+1 on the locked read-modify-write paths:
  # append, edit_note), so the lock never de-TOASTs the notes copy.
  # S3 prune (names on, 2026-11-13): every by-path lookup first asks
  # whether the vault holds a folder moved without a cascade
  # (`Location.named?/2`, one cached-plan probe of `folders_moved_live`,
  # 1 buffer), inside a tenant transaction it already runs in: +1 on every
  # path below that looks a path up. One probe per operation: a rename's
  # claim hands its answer to the row checks, a read-modify-write's read to
  # its write (`named?:`), so append, edits and rename are +1 too. It buys
  # back the 7 ms of planning the unnamed lookup paid for the walk and name
  # arms in every vault (staging MCP read_notes 40 ms against 0.83.0's 21).
  # Release M (notes.path_* read switch): a note's path is read from its
  # folder row plus its name in every vault, so every path below that shows
  # a note reads that note's folder chain, ONE statement of O(depth)
  # primary-key probes per batch (`Location.chains/1`): +1 on the catch-up
  # page, GET notes/*path (its link targets), append, the checkpoint tick,
  # the idle update (its checkpoint) and room open. The manifest adds the
  # vault's location columns and its chains (+2; O(notes) small columns,
  # covered by `notes_manifest_name`).
  # Release P (prod's shape, `path_contracted`): a live note stores no path,
  # so
  #   * every lookup of a note by path first resolves its folder row
  #     (`Folders.Rows.walk_ids/4`, ONE statement of index probes per batch of
  #     paths): +1 per lookup. One on get_notes, GET, create, update and the
  #     deletes; two on append, edit_note and write_note (the unlocked read,
  #     then the locked one); three on a rename (the claim, the row, the
  #     target);
  #   * a read that returned a stored path now reads the note's folder chain
  #     (`Location.chains/1`): +1 on get_notes, update, edit_note, write_note,
  #     the checkpoint tick, a rename's index settle and each room bind (room
  #     open, idle). After the transaction it is one of its own: +4 (begin,
  #     enter, chain, commit) on REST append and on a rename's claim.
  #     The checkpoint tick reads the same chain twice, once for the row
  #     (`with_keyless_path/3`) and once for its announce (`shown_path/3`);
  #   * the manifest reads the locations with the notes: -1.
  # The numbers in the notes on each path below are from before it.
  @budgets %{
    # Read target 5. begin, tenant_enter, the note, commit.
    "mcp read_notes" => 7,
    # Three paths, the same four: the notes come in one statement.
    "mcp read_notes 3 paths" => 7,
    # 20 non-markdown paths cost what 20 markdown ones do: the batch reads no
    # per-note CRDT state (#2486 round 6 removed a per-note state read).
    "mcp read_notes 20 canvas paths" => 7,
    # begin, enter, the page (rows + budget), commit; one resolve chunk:
    # begin, enter, tail rows, commit.
    "catch-up page" => 9,
    # As "mcp read_notes", plus the local auth provider's users lookup by
    # `sub` (not cached; an API key resolves through the :api_key cache). The
    # grant behind the token's `gid` is read from the `:oauth_grant` cache:
    # 0 queries warm.
    "mcp read_notes oauth" => 8,
    # Every 60 s cache cold: the warm 5, the ONE grant query
    # (`OAuth.load_grant/1`: liveness, levels, owner, granted_at), the
    # subscription block (4), the onboarding gate's users row, the vault list
    # block (4), the `mcp_tool_calls_per_min` override lookup (1, the
    # OAuth tools/call budget, 2026-10-24; warm it is the override cache),
    # and the `note_split` ledger read behind `Notes.Keys.ids?/0` (1, a 60 s
    # cache too; the reset missed it until 2026-11-02, so a cold run paid it
    # only when the entry happened to have expired). Prod also pays the
    # `note_name` ledger read behind `Notes.Location.on?/0` once a minute per
    # node (18 cold there); the suite excludes it by config
    # (`config/test.exs` `:name_reads_ledger`).
    # +1 (19): the `account_paused` quarantine read (`ClientGate.paused/1`,
    # 2026-11-19), one cached indexed query per user per 60 s (the
    # `:billing_override` entry); warm it is an ETS hit.
    # +1 (20): the `interactions_per_day` override lookup (2026-12-08), the
    # same cached read as `mcp_tool_calls_per_min`; warm it is an ETS hit.
    # +8 (28), release P: the folder walk and chain of the warm 7, the
    # `notes_name_live` guard (1) and `PathWrites.contracted?/0` (5). A load
    # inside a transaction is cached only after it commits, so each of the
    # tool's five asks reads the catalog, once a minute per node.
    # +1 (29): the user's own plugin minimum (`ClientGate.minimum/1`,
    # 2027-01-01), the same cached read as `account_paused`; warm it is an ETS hit.
    "mcp read_notes oauth cold" => 29,
    # Each kept query required:
    #  1 rotation lock: a write reads it fresh from the DB (RotationGate).
    #  2, 3, 11 begin / tenant_enter / commit: the one tenant txn (RLS).
    #  4 note row: the write's base. 5 crdt tail: the merge replays it.
    #  6 vault change_seq bump: the seq the write is stamped with.
    #  7 note UPDATE: the write itself.
    #  8 open revision touch (it returns the open row): history.
    #  9, 10 the NoteCommitted outbox INSERT + its pg_notify, in the write's
    #  transaction (R6, -2): it replaced four post-write Oban queries (the
    #  EmbedNote unique check + scheduled_at replace, the ExtractNoteLinks and
    #  FinalizeRevision unique checks), which the dispatcher job now runs.
    # Replacing now needs a base_hash (#2480), so the write is append_to_note's
    # optimistic read-modify-write: +1, the locked re-read of the row the
    # base was checked against. The plugin's REST push below still costs 12.
    "mcp write_note update" => 17,
    # As write_note, with 4 the unlocked read and 5 the locked re-read of the
    # optimistic read-modify-write (Task 7 ruling F1) instead of the tail read
    # (the tail rides in the read statement).
    "mcp append_to_note" => 17,
    # With `mcp_vault_index` on: one more tenant transaction (3) after the
    # call's own, for the index lookup and, with an index found, its folder
    # path (1) and the check for a folder this save made (the walk, then the
    # rows' age: 2). list_vaults
    # adds its lookup per vault inside one transaction; this user has one.
    "mcp append_to_note with index" => 27,
    "mcp list_vaults with index" => 8,
    # Facts of the folder, its index, and the titles a name is suggested from.
    "mcp setup_index" => 29,
    # As append_to_note, but the note read (and the section parse it feeds)
    # runs before the request transaction, in its own short one (+3: begin,
    # enter, commit), so a seconds-long parse holds no pool connection.
    "mcp edit_note" => 20,
    # rotation lock, begin, enter, the note row (found once), seq bump,
    # tombstone, usage_meters, the index-delete job insert + its pg_notify,
    # the release joining the warm-up's pending release job (one UPDATE, no
    # insert: ReleaseIndexEntries.enqueue/3 coalesces per vault), commit.
    # 14, raised from 13: the result's `restorable_until` reads when the
    # 28-day trash window starts (`Trash.switch_at/0`, one primary-key read).
    # Not cached: a stale answer would promise a date the purge disagrees with.
    "mcp delete_note" => 14,
    # Read target 5; floor 6: begin, enter, change_seq (it decides whether the
    # rows are read at all), notes rows, attachments rows, commit. The notes
    # read also carries the moved-folder probe (O(1) folder rename plan,
    # #2523); the folder rows (+1, the folder-op wire, always on since
    # release Q2). The
    # notes' locations (+1) and the folder chains (+1, only when a listed
    # note is derivable): release M's read, which the suite gets with release
    # N's write gate closed. Gate open, the locations ride the notes read
    # (8, EngramWeb.ManifestLocationFoldTest).
    "GET sync/manifest" => 8,
    "GET notes/*path" => 8,
    # The plugin's push: rotation lock, begin, enter, note row, crdt tail, seq
    # bump, UPDATE, revision touch, outbox INSERT + pg_notify, commit. The
    # response's links are parsed from its content: no note_links read.
    "POST notes update" => 14,
    # Rotation lock, begin, enter, path lookup, notes cap (usage_meters),
    # path-collision probe, seq bump, INSERT, the inserted row's re-read,
    # usage_meters increment, the NoteCommitted outbox INSERT + its pg_notify
    # (R6, -2: was the EmbedNote and ExtractNoteLinks unique check + insert,
    # 4), the vault_populated probe, the folder row lookup
    # (`Folders.Rows.ensure/4`: one indexed probe by path hash when the folder
    # is not the root), commit. The response's links are parsed from its
    # content: no note_links read.
    "POST notes create" => 17,
    # The read, the write and the response's note_links read are three short
    # tenant transactions, not one (+6: two more begin/enter/commit), so the
    # merge and encryption hold no pool connection and the links read runs
    # after the write committed.
    "POST notes/append" => 27,
    # Not consolidated in Task 10b (no query-classify item; a rename claims its
    # path in the vault index room, which must commit before the row txn):
    #  1-4 claim validation txn (note ids at the paths).
    #  5 the claim's own fresh rotation lock (a socket's user is stale).
    #  6-12 index room fold (per-vault advisory lock, snapshot, one tail
    #  window read, snapshot upsert). The lock (+1) serializes roomless folds
    #  so concurrent release chunks cannot overwrite each other's snapshot.
    #  The separate tail-ids read is gone (-1, #2306): the fold prunes exactly
    #  the ids its replay applied.
    #  13-22 rename txn (2 note reads, seq, the destination folder row probe,
    #  UPDATE, tombstone INSERT, note body).
    #  23-24 the link-rewrite job insert + its pg_notify. The unique repath
    #  job (own txn, -4) is gone: R3a, a rename makes no Qdrant write.
    #  25-29 idle-room fanout (fresh users row + note read). 30-33 links txn.
    #  34-40 S1 name terms after the commit (`NameTerms.on_note_written/2`):
    #  begin, enter, the row check + current terms in one SELECT, DELETE of
    #  the old name's terms, INSERT of the new name's, the stamp UPDATE,
    #  commit. Constant: each a set-based statement over at most 32 rows;
    #  a note with no terms yet (this test) skips the DELETE, so 39 here.
    #  +8 the after-transaction settle (#2622): the rotation-gate users read
    #  and one roomless index fold (begin, enter, advisory lock, snapshot,
    #  tail window, the committed row's meta read, commit). Constant; it writes
    #  nothing when the entry already matches. 47 here.
    "POST notes/rename" => 56,
    # begin, enter, the note row, seq bump, tombstone, usage_meters, the
    # index-delete job insert + its pg_notify, the release joining the
    # warm-up's pending release job (one UPDATE, no insert), commit. With no
    # release pending it is the UPDATE (0 rows) + insert + notify instead.
    "DELETE notes/*path" => 12,
    # Warm: every loader is a cache hit; what remains is the controller's one
    # tenant block (begin, enter, commit), opened unconditionally (fix round 1
    # ruling: bootstrap's DB work runs in ONE block).
    "GET /api/bootstrap" => 3,
    # Bootstrap target 5; floor 19. Auth plug, before the controller (its own
    # cached lookups, cold after 60 s): 1-5 API key lookup (BEGIN, lookup role,
    # key row with its vault scope in one statement, role reset, COMMIT), 6
    # users row, 7-10 subscription in its tenant block. Controller, one block:
    # 11, 12, 19 begin / enter / commit; 13, 15, 16 vault list, read by
    # has_vault?, the vault count and the vaults payload (a load inside a
    # transaction is stored only after commit, so the block's later reads miss
    # too); 14 onboarding actions; 17, 18 per-vault note and attachment
    # counts. (The index-cap override and live note count left with the cap.)
    "GET /api/bootstrap cold" => 19,
    "GET folders" => 4,
    "GET tags" => 4,
    # Task 7b. The old "crdt_msg update" (40) was a keystroke (7) plus a
    # checkpoint tick (33) that a timer happened to fire inside the window.
    # Split, and the tick is driven by hand so both counts are exact.
    # delta: the one-statement append in its tenant txn.
    "CRDT delta" => 4,
    # tick: the rotation lock read (#1341: the cached user may not have seen
    # another node's lock, and the checkpoint encrypts) plus one checkpoint txn
    # (10: BEGIN, tenant_enter, note read, next_seq, note write, tail prune,
    # revisions read + 2 inserts, COMMIT) plus the dispatcher job insert and
    # Oban's pg_notify. +1 (S5, #2609): the vault's moved-folder bit
    # (`Location.shown_path/3`, one `folders_moved_live` index probe), so the
    # post-commit announce carries the path the note is SHOWN at.
    "CRDT checkpoint tick" => 16,
    # idle (was 48): bind 5 + delta 4 + the exit checkpoint 14 + the exit's
    # re-time of a CheckpointNote snoozed behind this room (one UPDATE on
    # oban_jobs, `CheckpointNote.retime_snoozed/1`, #2085 review).
    "CRDT crdt_doc_update idle" => 27,
    # open (was 25 at bee71923, 13 before wave 3): the channel's ownership +
    # path read 4 (`Notes.live_note_path/3`) + bind 5.
    "CRDT room open" => 11
  }

  setup {Engram.Fixtures, :cached_write_gates}

  setup %{conn: conn} do
    EngramWeb.RateLimiter.reset_buckets!()
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test Vault", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    authed = put_req_header(conn, "authorization", "Bearer #{api_key}")

    notes =
      for path <- ["Work/Existing.md", "Work/Other.md", "Home/Third.md", "p.md", "idle.md"] do
        {:ok, note} =
          Engram.Notes.upsert_note(
            user,
            vault,
            %{
              "path" => path,
              "content" => "# #{path}\n\n## Body\n\nbody [[Other]]\n",
              "mtime" => 1_000.0
            },
            actor: "api"
          )

        {path, note}
      end
      |> Map.new()

    %{conn: authed, user: user, vault: vault, notes: notes}
  end

  # The request-lookup caches (`Engram.Cache`). Every count below is taken with
  # them in ONE stated state: cleared, then warmed by `warm` (the measured call
  # itself when `true`), as on a long-lived prod node. The file is async: false,
  # so no other test's setup can clear them between the warm-up and the
  # measurement.
  #
  # `tenant_exit_sandbox` is dropped from the count: the sandbox runs every
  # transaction as a savepoint, so `with_tenant` must reset tenant + role by
  # hand there, but in prod a top-level block's COMMIT does it for free (Task
  # 10a, pinned on a real pool by `Engram.Repo.TenantTxnCommitResetTest`). A
  # `tenant_exit` from a block nested in a plain transaction is real and
  # still counts.
  defp measure(name, warm, fun) do
    Engram.DataCase.clear_request_caches()

    cond do
      warm == :cold ->
        fun.()
        clear_short_ttl_caches()

      warm == true ->
        fun.()

      true ->
        warm.()
    end

    {result, recorded} = QueryRecorder.record(fun)
    qs = Enum.reject(recorded, &(&1.source == "tenant_exit_sandbox"))
    budget = Map.fetch!(@budgets, name)
    report = "#{name}: #{length(qs)} queries (budget #{budget})\n" <> QueryRecorder.format(qs)

    assert length(qs) == budget, report
    result
  end

  # Every cache with a TTL of 60 s or less: what a page load more than 60 s
  # after the last one finds empty on a long-lived node. The hour-plus caches
  # (DEK, plan, entitlement, terms, legal) stay warm, as they would be.
  defp clear_short_ttl_caches do
    Engram.DataCase.clear_request_caches()

    for c <- [:billing_override, :onboarding_gate, :path_write_gate],
        do: Engram.Cache.clear_local(c)
  end

  defp tool_ok!(conn) do
    assert conn.status == 200
    refute json_response(conn, 200)["result"]["isError"]
    conn
  end

  describe "MCP" do
    test "mcp read_notes", %{conn: conn} do
      measure("mcp read_notes", true, fn ->
        conn |> call_tool("read_notes", %{"paths" => ["Work/Existing.md"]}) |> tool_ok!()
      end)
    end

    test "mcp read_notes 20 canvas paths", %{conn: conn, user: user, vault: vault} do
      paths = for i <- 1..20, do: "Boards/b#{i}.canvas"

      for p <- paths do
        {:ok, _} =
          Engram.Notes.upsert_note(
            user,
            vault,
            %{"path" => p, "content" => ~s({"nodes":[],"edges":[]}), "mtime" => 1_000.0},
            actor: "api"
          )
      end

      measure("mcp read_notes 20 canvas paths", true, fn ->
        conn |> call_tool("read_notes", %{"paths" => paths}) |> tool_ok!()
      end)
    end

    test "mcp read_notes 3 paths", %{conn: conn} do
      paths = ["Work/Existing.md", "Work/Other.md", "Missing.md"]

      conn =
        measure("mcp read_notes 3 paths", true, fn ->
          conn |> call_tool("read_notes", %{"paths" => paths}) |> tool_ok!()
        end)

      text = tool_text(conn)
      assert text =~ "body [[Other]]"
      assert text =~ "Note not found: Missing.md"
    end

    test "mcp write_note update", %{conn: conn, user: user} do
      bodies = ["# New\n\nhello\n", "# New\n\nv1\n", "# New\n\nv2\n"]
      call_tool(conn, "write_note", %{"path" => "Work/New.md", "content" => hd(bodies)})

      # Replacing needs the base_hash of the text it replaces (#2480). Hashed
      # up front so the measured call counts only the write's own queries.
      bases = Enum.map(bodies, &elem(Engram.Notes.content_hash(user, &1), 1))
      Process.put(:qb_writes, Enum.zip(tl(bodies), bases))

      measure("mcp write_note update", true, fn ->
        [{body, base} | rest] = Process.get(:qb_writes)
        Process.put(:qb_writes, rest)

        conn
        |> call_tool("write_note", %{
          "path" => "Work/New.md",
          "content" => body,
          "base_hash" => base
        })
        |> tool_ok!()
      end)
    end

    test "mcp append_to_note", %{conn: conn} do
      measure("mcp append_to_note", true, fn ->
        conn
        |> call_tool("append_to_note", %{"path" => "Work/Existing.md", "text" => "appended"})
        |> tool_ok!()
      end)
    end

    test "mcp append_to_note with index", %{conn: conn, user: user, vault: vault} do
      Engram.ServiceConfig.put_override(:mcp_vault_index, true)

      {:ok, _} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{"path" => "_index.md", "content" => "Rules", "mtime" => 1.0},
          actor: "api"
        )

      # The setup's folders are seconds old, so they would count as new.
      Engram.Repo.with_tenant!(user.id, fn ->
        Engram.Repo.update_all(Engram.Folders.Folder,
          set: [inserted_at: ~U[2026-01-01 00:00:00.000000Z]]
        )
      end)

      measure("mcp append_to_note with index", true, fn ->
        conn
        |> call_tool("append_to_note", %{"path" => "Work/Existing.md", "text" => "appended"})
        |> tool_ok!()
      end)
    end

    test "mcp list_vaults with index", %{conn: conn} do
      Engram.ServiceConfig.put_override(:mcp_vault_index, true)

      measure("mcp list_vaults with index", true, fn ->
        conn |> call_tool("list_vaults", %{}) |> tool_ok!()
      end)
    end

    test "mcp setup_index", %{conn: conn} do
      Engram.ServiceConfig.put_override(:mcp_vault_index, true)

      measure("mcp setup_index", true, fn ->
        conn |> call_tool("setup_index", %{"folder" => "Work"}) |> tool_ok!()
      end)
    end

    test "mcp edit_note", %{conn: conn} do
      measure("mcp edit_note", true, fn ->
        conn
        |> call_tool("edit_note", %{
          "path" => "Work/Existing.md",
          "mode" => "insert_section",
          "heading" => "Body",
          "content" => "x"
        })
        |> tool_ok!()
      end)
    end

    test "mcp delete_note", %{conn: conn} do
      call_tool(conn, "write_note", %{"path" => "Work/New.md", "content" => "# New\n"})

      # Warm-up deletes another note; the measured call is the same path.
      warm = fn -> call_tool(conn, "delete_note", %{"path" => "Work/Other.md"}) end

      measure("mcp delete_note", warm, fn ->
        conn |> call_tool("delete_note", %{"path" => "Work/New.md"}) |> tool_ok!()
      end)
    end
  end

  # An OAuth access token resolves its grant (`gid`) server-side on every
  # request (`Engram.OAuth.expand_claims/1`), through the `:oauth_grant`
  # cache. Warm, that costs nothing over an API key's read; cold, the one
  # grant query.
  describe "MCP over an OAuth access token" do
    setup %{user: user} do
      user = ensure_external_id(user)

      {:ok, client} =
        Engram.OAuth.register_client(%{
          "redirect_uris" => ["https://client.example/cb"],
          "client_name" => "Client"
        })

      {verifier, challenge} = Engram.OAuthHelpers.pkce_pair()

      {:ok, validated} =
        Engram.OAuth.validate_authorization_request(%{
          "client_id" => client.client_id,
          "redirect_uri" => "https://client.example/cb",
          "response_type" => "code",
          "code_challenge" => challenge,
          "code_challenge_method" => "S256",
          "scope" => "mcp"
        })

      {:ok, url} = Engram.OAuth.mint_authorization_code(user, validated, :all, nil)

      {:ok, tokens} =
        Engram.OAuth.exchange_authorization_code(%{
          "code" => Engram.OAuthHelpers.code_from_redirect(url),
          "redirect_uri" => "https://client.example/cb",
          "client_id" => client.client_id,
          "code_verifier" => verifier
        })

      %{
        oauth: put_req_header(build_conn(), "authorization", "Bearer #{tokens.access_token}")
      }
    end

    test "mcp read_notes oauth", %{oauth: conn} do
      measure("mcp read_notes oauth", true, fn ->
        conn |> call_tool("read_notes", %{"paths" => ["Work/Existing.md"]}) |> tool_ok!()
      end)
    end

    test "mcp read_notes oauth cold", %{oauth: conn} do
      measure("mcp read_notes oauth cold", :cold, fn ->
        conn |> call_tool("read_notes", %{"paths" => ["Work/Existing.md"]}) |> tool_ok!()
      end)
    end
  end

  describe "REST" do
    defp ok!(conn) do
      assert conn.status == 200
      conn
    end

    test "GET sync/manifest", %{conn: conn} do
      measure("GET sync/manifest", true, fn -> conn |> get("/api/sync/manifest") |> ok!() end)
    end

    test "GET notes/*path", %{conn: conn} do
      measure("GET notes/*path", true, fn ->
        conn |> get("/api/notes/Work/Existing.md") |> ok!()
      end)
    end

    # The Obsidian plugin's push (it reports its version, so it needs no
    # base_hash, #2480): the hot REST write.
    test "POST notes update", %{conn: conn} do
      measure("POST notes update", true, fn ->
        conn
        |> put_req_header("x-plugin-version", "9.9.9")
        |> post("/api/notes", %{
          path: "Work/Existing.md",
          content: "# E\n\nv#{System.unique_integer()}",
          mtime: 2_000.0
        })
        |> ok!()
      end)
    end

    test "POST notes create", %{conn: conn} do
      measure("POST notes create", true, fn ->
        conn
        |> post("/api/notes", %{
          path: "Work/New#{System.unique_integer([:positive])}.md",
          content: "# N\n",
          mtime: 2_000.0
        })
        |> ok!()
      end)
    end

    test "POST notes/append", %{conn: conn} do
      measure("POST notes/append", true, fn ->
        conn |> post("/api/notes/append", %{path: "Work/Other.md", text: "more"}) |> ok!()
      end)
    end

    test "POST notes/rename", %{conn: conn} do
      # Warm-up renames another note: the request's per-user lookups (e.g. the
      # plan limit the rename checks) are then warm, as on a long-lived node.
      warm = fn ->
        post(conn, "/api/notes/rename", %{old_path: "Work/Other.md", new_path: "Work/Other2.md"})
      end

      measure("POST notes/rename", warm, fn ->
        conn
        |> post("/api/notes/rename", %{old_path: "Home/Third.md", new_path: "Home/Third2.md"})
        |> ok!()
      end)
    end

    test "DELETE notes/*path", %{conn: conn} do
      # Warm-up deletes another note (see the rename test).
      measure("DELETE notes/*path", fn -> delete(conn, "/api/notes/Work/Other.md") end, fn ->
        conn |> delete("/api/notes/Home/Third.md") |> ok!()
      end)
    end

    test "GET /api/bootstrap", %{conn: conn} do
      measure("GET /api/bootstrap", true, fn -> conn |> get("/api/bootstrap") |> ok!() end)
    end

    # Warmed once, then every 60 s-TTL cache cleared: the same user's next
    # page load more than 60 s later (see clear_short_ttl_caches/0).
    test "GET /api/bootstrap cold", %{conn: conn} do
      measure("GET /api/bootstrap cold", :cold, fn -> conn |> get("/api/bootstrap") |> ok!() end)
    end

    test "GET folders", %{conn: conn} do
      measure("GET folders", true, fn -> conn |> get("/api/folders") |> ok!() end)
    end

    test "GET tags", %{conn: conn} do
      measure("GET tags", true, fn -> conn |> get("/api/tags") |> ok!() end)
    end
  end

  describe "sync" do
    test "catch-up page", %{user: user, vault: vault} do
      %{changes: changes} =
        measure("catch-up page", true, fn ->
          {:ok, page} = Engram.Notes.list_changes_by_seq(user, vault, 0)
          page
        end)

      assert length(changes) == 5
    end
  end

  describe "CRDT channel" do
    # Plug.Conn also exports push/3, so go through the module.
    defp chan_push(socket, event, payload), do: Phoenix.ChannelTest.push(socket, event, payload)

    defp join(user, vault) do
      {:ok, _, joined} =
        subscribe_and_join(
          socket(EngramWeb.UserSocket, "user_#{user.id}", %{
            current_user: user,
            current_api_key: nil
          }),
          EngramWeb.CrdtChannel,
          "crdt:#{user.id}:#{vault.id}",
          %{"crdt_proto" => 2}
        )

      Sandbox.allow(Engram.Repo, self(), joined.channel_pid)
      joined
    end

    defp delta_frame(socket, doc_id, prefix) do
      ref = chan_push(socket, "crdt_doc_state", %{"doc_id" => doc_id})
      assert_reply ref, :ok, %{b64: b64}, 10_000
      {:ok, doc} = CrdtBridge.doc_from_state(Base.decode64!(b64))
      {:ok, sv} = Yex.encode_state_vector(doc)
      Yex.Text.insert(Yex.Doc.get_text(doc, "content"), 0, prefix)
      {:ok, update} = Yex.encode_state_as_update(doc, sv)
      {:ok, frame} = Yex.Sync.message_encode({:sync, {:sync_update, update}})
      {doc, frame}
    end

    # The room's own cached lookups, as a resident room on a warm node has them:
    # the user (bind, checkpoint) and its subscription (the history gate).
    defp warm_room_lookups(user) do
      Engram.Accounts.get_user(user.id)
      Engram.Billing.get_subscription(user)
    end

    # No timer-driven checkpoint lands in a measured window: the tick test
    # fires it by hand. Read by the timer at room start.
    setup do
      prev = Application.get_env(:engram, Engram.Notes.CrdtCheckpointTimer, [])
      on_exit(fn -> Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer, prev) end)

      Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer,
        settle_ms: 600_000,
        ceiling_ms: 600_000,
        eager_ms: 600_000
      )
    end

    defp step1(socket, doc_id) do
      {:ok, {:sync_step1, sv}} = Yex.Sync.get_sync_step1(CrdtBridge.new_doc())
      {:ok, step1} = Yex.Sync.message_encode({:sync, {:sync_step1, sv}})
      chan_push(socket, "crdt_msg", %{"doc_id" => doc_id, "b64" => Base.encode64(step1)})
      assert_push "crdt_msg", %{"doc_id" => _}, 3000
    end

    defp await_no_room(note_id, attempts \\ 300) do
      cond do
        is_nil(Engram.Notes.CrdtRegistry.lookup(note_id)) -> :ok
        attempts == 0 -> flunk("room never exited")
        true -> Process.sleep(10) && await_no_room(note_id, attempts - 1)
      end
    end

    # A keystroke on a resident room: the room's tail append, acked after it.
    test "CRDT delta", %{user: user, vault: vault, notes: notes} do
      note = notes["p.md"]
      _ = join(user, vault)
      socket = join(user, vault)
      {_, warm_frame} = delta_frame(socket, note.id, "W-")
      {_, frame} = delta_frame(socket, note.id, "A-")
      step1(socket, note.id)

      warm = fn ->
        warm_room_lookups(user)

        ref =
          chan_push(socket, "crdt_msg", %{"doc_id" => note.id, "b64" => Base.encode64(warm_frame)})

        assert_reply ref, :ok, _, 3000
      end

      measure("CRDT delta", warm, fn ->
        ref = chan_push(socket, "crdt_msg", %{"doc_id" => note.id, "b64" => Base.encode64(frame)})
        assert_reply ref, :ok, _, 3000
      end)
    end

    # The room's debounced checkpoint, fired by hand after an edit.
    test "CRDT checkpoint tick", %{user: user, vault: vault, notes: notes} do
      note = notes["p.md"]
      _ = join(user, vault)
      socket = join(user, vault)
      {_, frame} = delta_frame(socket, note.id, "A-")
      step1(socket, note.id)
      ref = chan_push(socket, "crdt_msg", %{"doc_id" => note.id, "b64" => Base.encode64(frame)})
      assert_reply ref, :ok, _, 3000
      timer = Engram.CheckpointInterleave.timer_of(Engram.Notes.CrdtRegistry.lookup(note.id))

      measure("CRDT checkpoint tick", fn -> warm_room_lookups(user) end, fn ->
        send(timer, :tick)
        :sys.get_state(timer)
      end)
    end

    # A room-free write: a room starts for it, appends, checkpoints and exits.
    test "CRDT crdt_doc_update idle", %{user: user, vault: vault, notes: notes} do
      idle = notes["idle.md"]
      _ = join(user, vault)
      socket = join(user, vault)
      {_, frame} = delta_frame(socket, idle.id, "B-")

      measure("CRDT crdt_doc_update idle", fn -> warm_room_lookups(user) end, fn ->
        ref =
          chan_push(socket, "crdt_doc_update", %{
            "doc_id" => idle.id,
            "b64" => Base.encode64(frame)
          })

        assert_reply ref, :ok, _, 3000
        await_no_room(idle.id)
      end)
    end

    # A read-only open, then the room exits: nothing to fold, so the exit
    # writes nothing (it was a whole compaction checkpoint transaction that
    # rewrote the same snapshot).
    test "CRDT read-only room exit writes no checkpoint", %{
      user: user,
      vault: vault,
      notes: notes
    } do
      note = notes["Home/Third.md"]

      xmin = fn ->
        Engram.Repo.query!("SELECT xmin::text FROM notes WHERE id = $1", [
          Ecto.UUID.dump!(note.id)
        ]).rows
      end

      before = xmin.()

      _ = join(user, vault)
      socket = join(user, vault)
      step1(socket, note.id)
      Process.unlink(socket.channel_pid)
      :ok = close(socket)
      await_no_room(note.id)

      assert xmin.() == before
    end

    # A read-only open: the handshake that starts a room on an existing note.
    test "CRDT room open", %{user: user, vault: vault, notes: notes} do
      _ = join(user, vault)
      socket = join(user, vault)

      measure("CRDT room open", fn -> warm_room_lookups(user) end, fn ->
        step1(socket, notes["Work/Other.md"].id)
      end)
    end
  end

  # Attachments v3 (spec 2026-12-16 section 12): download-targets reads its
  # rows in one statement whatever their number or format, so 20 v3 targets
  # (the segment index rides on the row) cost what one v2 target does, and
  # the read flag, the index cap and the format checks add no query.
  test "download-targets: 20 v3 rows cost the queries of one v2 row", %{
    conn: conn,
    user: user,
    vault: vault
  } do
    import Ecto.Query, only: [from: 2]

    Engram.ServiceConfig.put_override(:direct_attachments, true)
    insert(:subscription, user: user, tier: "pro", status: "active")

    paths =
      for n <- 0..20 do
        path = "att/#{n}.png"

        {:ok, att} =
          Engram.Attachments.upsert_attachment(user, vault, %{path: path, content: "x#{n}"})

        if n > 0 do
          {1, _} =
            Engram.Repo.update_all(
              from(a in Engram.Attachments.Attachment, where: a.id == ^att.id),
              [
                set: [
                  encryption_version: 3,
                  segment_index: :crypto.strong_rand_bytes(36),
                  sealed_size: 31
                ]
              ],
              skip_tenant_check: true
            )
        end

        path
      end

    [v2 | v3] = paths

    # Warm (and save any unpinned version), then count.
    count = fn body ->
      post(conn, "/api/attachments/download-targets", body) |> json_response(200)

      {resp, recorded} =
        QueryRecorder.record(fn ->
          post(conn, "/api/attachments/download-targets", body) |> json_response(200)
        end)

      {resp, Enum.count(recorded, &(&1.source != "tenant_exit_sandbox"))}
    end

    {%{"targets" => [%{"status" => 200}]}, one_v2} = count.(%{paths: [v2]})
    {%{"targets" => targets}, many_v3} = count.(%{paths: v3, formats: [2, 3]})

    assert length(targets) == 20
    assert Enum.all?(targets, &(&1["status"] == 200 and &1["format"] == 3))
    assert many_v3 == one_v2
  end

  # The v5 rebuild-ledger gauge polls on a timer in its own process; a tick
  # inside a measured window made "REST POST notes create" read 17 of 16.
  # The recorder drops the poller's read, never a request path's.
  test "the recorder skips the ledger poller's read, not a direct one" do
    {_, polled} = QueryRecorder.record(&Engram.PromEx.Indexing.execute_rebuild_ledger/0)
    {_, direct} = QueryRecorder.record(&Engram.Rebuild.ledger/0)

    refute Enum.any?(polled, &(&1.source == "rebuild_ledger"))
    assert Enum.any?(direct, &(&1.source == "rebuild_ledger"))
  end
end
