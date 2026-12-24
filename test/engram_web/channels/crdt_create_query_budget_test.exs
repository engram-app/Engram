defmodule EngramWeb.CrdtCreateQueryBudgetTest do
  # Pins the SQL cost of one first-sync `crdt_create` carrying a genesis body.
  # The channel handles creates inline, so per-create statements bound
  # first-sync throughput (#1877). Exact counts for the stated cache state
  # (request caches cleared, then warmed by one create): update them when a
  # reduction lands; a rise means a new round trip crept onto the hot path.
  use EngramWeb.ChannelCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Crypto, Repo, TenantQueryCounter, Vaults}
  alias Engram.Notes.CrdtBridge

  # 57 -> 50 (Task 7b): the seed's checkpoint inserts one NoteCommitted
  # dispatcher job instead of the embed clamp read plus three unique inserts.
  # 50 -> 51: the seed's checkpoint reads the rotation lock from the DB
  # (#1341: the cached user may not have seen another node's lock).
  # 51 -> 46, 7 -> 6: the relocate-claim probe no longer opens its own
  # transaction to classify the id; a create that claims nothing classifies once.
  # 46 -> 42, 6 -> 5: the vault_populated probe runs inside the row
  # transaction instead of opening its own after commit.
  # 42 -> 26, 5 -> 1: the genesis seed runs inside the row transaction
  # (#1409 open half), so its with_tenant legs join it instead of opening
  # their own.
  # 26 -> 24: link targets resolve on read, so a create no longer enqueues a
  # RebindNoteLinks job (insert + pg_notify).
  # 24 -> 15: the genesis body goes into the INSERT (the channel decodes the
  # frame first), so the seed's in-transaction checkpoint (row and tail
  # reads, version read, second seq, notes UPDATE, revision, read-back) is
  # gone. One notes version per create instead of two.
  # 15 -> 17: the create files its note under a folder, so the folder row is
  # found or created in the row transaction (`Folders.Rows.ensure/4`: one probe
  # by path hash, plus one insert when the folder is new, as `F` is here; an
  # existing folder costs the probe alone).
  # 17 -> 18: R8 release N, the create brings its `note_bodies` row in step
  # itself (`NoteBody.sync!/3`; a no-op while the trigger is live).
  # 18 -> 19: S1 name terms (`Engram.Search.NameTerms`): the new folder's
  # terms, one set-based INSERT in the row transaction (its stamp rides the
  # folder INSERT). The note's own terms are written by its index pass, not
  # here, so the create still writes its row once.
  # 19 -> 20: S3 prune, the create's by-path lookup first probes whether the
  # vault holds a folder moved without a cascade (`Location.named?/2`, one
  # cached-plan statement in the row transaction), so an unmoved vault sends
  # 0.83.0's lookup, not one whose walk and name arms cost 7 ms to plan.
  # S6 step 3's one hash per path (`Engram.Folders.PathHmacs.put/2`) costs +1
  # per newly created folder LEVEL while the write stop is inert (the row is
  # inserted without its hash, then one statement releases and sets it).
  # With the stop on, as in these tests, the new row has no hash: no
  # statement. Gone with the column.
  # 20 -> 21: release Q2 retires the `folder_ops` switch, so the reply
  # always carries the note's folder chain (`Wire.create_reply/3`; prod had
  # the switch on). The chain walk runs inside the row transaction
  # (`Notes.genesis_crdt_note/5` `:in_txn`): one statement. Read after the
  # commit it was a tenant transaction of its own, 5 statements (25).
  # 21 -> 22: release P, a live note stores no path, so the create's by-path
  # lookup first resolves the folder row (`Folders.Rows.walk_ids/4`), then
  # reads the note by folder and name.
  # 22 -> 24: the plan's folder limit, only when the note's folder is new (as
  # `F` is here): the override read (cached for 60 s) and a count that stops at
  # the limit. An existing folder costs neither (the test below).
  @statements 24
  @tenant_txns 1
  @subscription_reads 0

  defp frame_for_content(content) do
    doc = CrdtBridge.new_doc()
    :ok = CrdtBridge.ingest_plaintext(doc, content)
    {:ok, update} = Yex.encode_state_as_update(doc)
    {:ok, frame} = Yex.Sync.message_encode({:sync, {:sync_update, update}})
    Base.encode64(frame)
  end

  setup {Engram.Fixtures, :cached_write_gates}

  setup do
    EngramWeb.RateLimiter.reset_buckets!()
    user = insert(:user)
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "Budget", Ecto.UUID.generate())

    {:ok, _, socket} =
      subscribe_and_join(
        user_socket(user),
        EngramWeb.CrdtChannel,
        "crdt:#{user.id}:#{vault.id}",
        %{
          "crdt_proto" => 2,
          "client_type" => "obsidian"
        }
      )

    Sandbox.allow(Repo, self(), socket.channel_pid)

    # Request caches cleared, then warmed by the vault's first note, so the
    # measured create is a steady-state one.
    Engram.DataCase.clear_request_caches()
    create(socket, "warm.md", "# warm\n\nbody")
    %{socket: socket}
  end

  defp create(socket, path, body) do
    ref =
      push(socket, "crdt_create", %{
        "doc_id" => Ecto.UUID.generate(),
        "path" => path,
        "b64" => frame_for_content(body)
      })

    assert_reply ref, :ok, %{genesis: "stored"}, 5_000
  end

  test "one seeded crdt_create stays inside its statement budget", %{socket: socket} do
    body = "---\ntags: [a]\n---\n# N\n\n" <> String.duplicate("Some [[Link]] text. ", 70)

    queries =
      TenantQueryCounter.count_matching_queries(
        fn -> create(socket, "F/n.md", body) end,
        fn _ -> true end,
        socket.channel_pid
      )

    tenant_txns = Enum.count(queries, &(&1 =~ "set_config('app.current_tenant', $1"))
    subscription_reads = Enum.count(queries, &(&1 =~ ~s(FROM "subscriptions")))

    assert length(queries) == @statements,
           "#{length(queries)} statements\n#{Enum.map_join(queries, "\n", &String.slice(&1, 0, 160))}"

    refute Enum.any?(queries, &(&1 =~ ~s(UPDATE "notes"))), "the create rewrote its own row"
    assert tenant_txns == @tenant_txns, "#{tenant_txns} tenant transactions"
    assert subscription_reads == @subscription_reads, "#{subscription_reads} tier reads"
  end

  test "a create in a folder the vault has reads no folder limit", %{socket: socket} do
    create(socket, "F/one.md", "# one")

    queries =
      TenantQueryCounter.count_matching_queries(
        fn -> create(socket, "F/two.md", "# two") end,
        &(&1 =~ "user_limit_overrides" or &1 =~ ~r{^SELECT count.*FROM "folders"}),
        socket.channel_pid
      )

    assert queries == []
  end

  # Lock order: every note writer (append, move, rename, get_note_for_update)
  # takes the vault row lock (`UPDATE vaults ... change_seq`) BEFORE it writes a
  # note row. A create that inserted first and locked after reversed that order
  # and deadlocked against them (Postgres 40P01), so the lock must come first.
  test "the create takes the vault seq lock before its insert", %{socket: socket} do
    queries =
      TenantQueryCounter.count_matching_queries(
        fn -> create(socket, "F/order.md", "# order") end,
        fn _ -> true end,
        socket.channel_pid
      )

    insert_at = Enum.find_index(queries, &(&1 =~ ~s(INSERT INTO "notes")))
    seq_at = Enum.find_index(queries, &(&1 =~ "change_seq = change_seq + 1"))

    assert insert_at && seq_at
    assert seq_at < insert_at, Enum.join(queries, "\n")
  end
end
