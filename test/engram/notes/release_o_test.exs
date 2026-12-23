defmodule Engram.Notes.ReleaseOTest do
  # Release O stops every read and write of the notes link-key columns
  # release P drops, and reads by name alone once names are the only address
  # (`Location.names_only?/0`), keeping release N's reads otherwise.
  use Engram.DataCase, async: false

  alias Engram.{
    Fixtures,
    KeylessNotes,
    Links,
    Notes,
    QueryPlan,
    QueryRecorder,
    Repo,
    ServiceConfig
  }

  alias Engram.Notes.Location

  setup do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp put(u, v, path) do
    {:ok, n} = Notes.upsert_note(u, v, %{"path" => path, "content" => "# x"}, actor: "api")
    n
  end

  defp notes_sql(fun) do
    {_, queries} = QueryRecorder.record(fun)
    QueryPlan.reading(queries, "notes")
  end

  defp names_only! do
    :ok = KeylessNotes.install_shape!()
    :ok = Fixtures.name_live_index!()
    :ok = ServiceConfig.put_override(:path_write_gate, true)
    assert Location.names_only?()
  end

  describe "link_keys_stamp" do
    # A release that still reads the link keys (N, after a rollback) trusts
    # them only while the stamp is current; O writes no keys, so it must
    # leave the stamp NULL. Then N's `stale` part (`*_link_keys_stale`
    # predicates, here verbatim) fetches the row and decrypts it.
    test "a keyed note O writes is stale to N's resolver", %{user: u, vault: v} do
      :ok = Fixtures.keyed_paths!()
      n = put(u, v, "A/Hub.md")

      %{rows: [[stamp, hmac_stale, ids_stale]]} =
        Repo.query!(
          "SELECT link_keys_stamp, " <>
            "link_keys_stamp IS DISTINCT FROM (path_nonce || $2::bytea), " <>
            "link_keys_v IS DISTINCT FROM $3 FROM notes WHERE id = $1",
          [Ecto.UUID.dump!(n.id), Links.link_keys_version(), Links.link_keys_code()]
        )

      assert stamp == nil
      assert hmac_stale
      assert ids_stale
    end
  end

  describe "link resolution decrypts" do
    defp decrypts(fun) do
      ref = make_ref()
      me = self()

      :telemetry.attach(
        "release-o-#{inspect(ref)}",
        [:engram, :links, :resolve],
        fn _, m, meta, _ -> send(me, {ref, m.decrypts, meta.hub}) end,
        nil
      )

      try do
        fun.()
      after
        :telemetry.detach("release-o-#{inspect(ref)}")
      end

      receive do
        {^ref, n, hub} -> {n, hub}
      after
        0 -> flunk("no [:engram, :links, :resolve] event")
      end
    end

    defp dangling(u, v, target) do
      {:ok, fk} = Engram.Crypto.dek_filter_key(u)
      hmac = Engram.Crypto.hmac_field(fk, Links.basename_key(target))
      Links.dangling_basenames(u, v, [%{target: target}], [hmac])
    end

    test "one decrypt per live note of the target's basename", %{user: u, vault: v} do
      for dir <- ["A", "B", "C"], do: put(u, v, "#{dir}/Hub.md")
      _ = put(u, v, "A/Other.md")

      assert {3, false} = decrypts(fn -> assert dangling(u, v, "Hub") == [] end)
    end

    test "past 50 the batch is a hub", %{user: u, vault: v} do
      _ = Fixtures.insert_notes!(u, v, for(i <- 1..51, do: %{path: "d#{i}/Hub.md"}))
      assert {51, true} = decrypts(fn -> dangling(u, v, "Hub") end)
    end
  end

  describe "lookups" do
    # Index absent (`notes_name_live` is not built): N's lookup, by stored
    # path key.
    test "names not the only address: release N's stored-key lookup", %{user: u, vault: v} do
      :ok = Fixtures.keyed_paths!()
      _ = put(u, v, "A/x.md")
      refute Location.names_only?()
      sql = notes_sql(fn -> assert Notes.note_exists?(u, v, "A/x.md") end)
      assert Enum.any?(sql, &(&1 =~ ~r/"path_(id|hmac)" = (ANY\()?\$/)), Enum.join(sql, "\n\n")
    end

    test "names the only address: by name, no stored path key", %{user: u, vault: v} do
      names_only!()
      _ = put(u, v, "A/x.md")
      sql = notes_sql(fn -> assert Notes.note_exists?(u, v, "A/x.md") end)
      all = Enum.join(sql, "\n\n")
      assert Enum.any?(sql, &(&1 =~ ~r/m\.name_key = \$/)), all
      refute Enum.any?(sql, &(&1 =~ ~r/"path_(id|hmac)" = (ANY\()?\$/)), all
      refute Enum.any?(sql, &(&1 =~ "RECURSIVE")), all
    end
  end

  # The tenant check no index can serve is right only beside the lookup by id.
  # Beside release N's `path_id` filter it reads every tenant's notes, so the
  # two must come from ONE `names_only?/0` answer: it is cached for a minute
  # and turns over between any two reads (a reopened ledger, a lost guard).
  test "names turning off mid-lookup never pairs the two lookups' halves", %{user: u, vault: v} do
    # Written before the gate opens, so it has a stored path and either lookup
    # finds it.
    :ok = Fixtures.keyed_paths!()
    _ = put(u, v, "A/x.md")
    names_only!()

    for nth <- 1..4 do
      :ok = ServiceConfig.put_override(:path_write_gate, true)

      sql =
        notes_sql(fn ->
          off_after_guard_read!(nth, fn -> assert Notes.note_exists?(u, v, "A/x.md") end)
        end)

      assert [lookup] = Enum.filter(sql, &(&1 =~ ~r/^SELECT .*FROM "notes" AS n0/s))
      assert lookup =~ "IS TRUE" == (lookup =~ "name_key = "), "read #{nth}:\n#{lookup}"
    end
  end

  # Turns the gate off right after this process's `nth` read of the name guard.
  defp off_after_guard_read!(nth, fun) do
    me = self()
    left = :counters.new(1, [])
    id = "guard-read-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:engram, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == me and meta.query =~ "i.indisvalid" do
          :counters.add(left, 1, 1)

          if :counters.get(left, 1) == nth,
            do: ServiceConfig.put_override(:path_write_gate, false)
        end
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(id)
    end
  end

  test "a path held in another vault, or by another user, is not found", %{user: u, vault: v} do
    names_only!()
    _ = put(u, v, "A/x.md")
    _ = put(u, v, "r.md")
    other = insert(:vault, user: u)
    {:ok, stranger} = Fixtures.user_with_dek_fixture()

    for path <- ["A/x.md", "r.md"] do
      assert Notes.note_exists?(u, v, path)
      refute Notes.note_exists?(u, other, path)
      refute Notes.note_exists?(stranger, v, path)
      assert {:error, :not_found} = Notes.get_note(u, other, path)
      assert :absent = Notes.delete_note_reporting(u, other, path)
    end
  end

  describe "names-only collision checks after the drop" do
    # The post-P shape (and the rollback-to-O shape): the live path indexes
    # gone, here inside the test's transaction. A move, rename or batch
    # move must not read a stored path key: with no index it reads the vault.
    defp drop_live_path_indexes! do
      for i <- ~w(notes_path_live notes_user_vault_path_v2),
          do: Repo.query!("DROP INDEX IF EXISTS #{i}")
    end

    defp path_key_reads(queries) do
      for %{sql: sql} <- queries,
          sql =~ ~s(FROM "notes"),
          sql =~ ~r/"path_(id|hmac)" = (ANY\()?\$/,
          # A tombstone read (`notes_path_tomb`, kept) is fine.
          not String.contains?(sql, ~s|NOT (n0."deleted_at" IS NULL)|),
          # `free_stale_slot`: gated on the index the drop removes, so it
          # plans to a one-time false filter and reads no row (pinned below).
          not String.contains?(sql, "to_regclass('notes_path_live') IS NOT NULL"),
          do: sql
    end

    test "a rename, a CRDT relocate and a batch move send no stored path key read", %{
      user: u,
      vault: v
    } do
      names_only!()
      a = put(u, v, "A/a.md")
      _ = put(u, v, "A/held.md")
      b = put(u, v, "B/b.md")
      drop_live_path_indexes!()

      {_, queries} =
        QueryRecorder.record(fn ->
          assert {:error, :conflict} = Notes.rename_note(u, v, "A/a.md", "A/held.md")
          assert {:ok, _} = Notes.rename_note(u, v, "A/a.md", "A/c.md")
          assert {:error, :id_conflict, _} = Notes.genesis_crdt_note(u, v, a.id, "A/held.md")
          # The relocate answers the path it moved to, not the old one.
          assert {:ok, %{path: "A/d.md"}} = Notes.genesis_crdt_note(u, v, a.id, "A/d.md")
          assert {:ok, _} = Notes.batch_move_notes(u, v, [b.id], {:path, "A"})
        end)

      assert path_key_reads(queries) == [], Enum.join(path_key_reads(queries), "\n\n")

      # As prod plans them (engram_app, RLS): no read of the vault's notes.
      for %{sql: sql, params: params} <- queries,
          sql =~ ~s(FROM "notes"),
          sql =~ ~r/^\s*(WITH|SELECT)/i do
        %{custom: plan} = QueryPlan.rls_plans(u.id, sql, params)
        refute plan =~ "Seq Scan on notes", "#{sql}\n\n#{plan}"
      end
    end
  end

  describe "the welcome seed under names only" do
    # Release Q1: the seed is keyless like every note (told apart by its root
    # name key); names-only reads find it by name.
    test "the welcome seed gets its ctime and its search id", %{user: u, vault: v} do
      names_only!()
      :ok = Engram.Vaults.WelcomeNote.seed(u, v)
      path = Engram.Vaults.WelcomeNote.path()

      %{^path => id} = Notes.note_ids_for_paths(u, v, [path])
      assert {:ok, 1} = Notes.set_client_ctimes(u, v, [%{path: path, ctime: 1_700_000_000}])

      %{rows: [[keyless?]]} =
        Repo.query!("SELECT path_hmac IS NULL FROM notes WHERE id = $1", [Ecto.UUID.dump!(id)])

      assert keyless?
    end
  end
end
