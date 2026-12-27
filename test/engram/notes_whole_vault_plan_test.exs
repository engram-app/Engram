defmodule Engram.NotesWholeVaultPlanTest do
  # Guard: the index each whole-vault read and each read by a list of ids
  # runs on, on its 7th execution (past the 5 custom plans Postgres tries
  # before it may switch a named statement to a GENERIC plan).
  #
  # Whole-vault live reads that do not state `kind = 'note'` (tag counts)
  # read `notes_user_vault_live (user_id, vault_id) WHERE deleted_at IS NULL`.
  # The folder counts group the live notes by `folder_ref_id` (R9.5 step 3),
  # an index-only scan of `notes_folder_ref_live_id`; the drift both folder
  # readers merge is a page of `notes_unresolved_folder`. Before it they
  # borrowed `notes_user_id_vault_id_basename_hmac_index`, the only other
  # live-only `(.., vault_id, ..)` index (prod 2026-11-02: 277 scans/h).
  #
  # Reads by a list of note ids fetch each id by primary key
  # (`Engram.Backfill.IdWindows.by_id/2`). As `id = ANY(ids)` beside the
  # vault filter they walked the whole vault on a vault-leading index once
  # the list held more than a handful of ids (staging, 200 ids:
  # `notes_recent_index`, filtering `id`).
  #
  # Each test asserts the custom plan (the call's own values) and the
  # generic plan (`PREPARE` under `force_generic_plan`, via
  # `QueryPlan.after_runs/3`), so the plan is right whichever one the
  # statement runs on after its 5th execution. The tenancy shape is set as
  # `NotesGenericPlanTest` sets it: `n_distinct = 40`, so the planner sees
  # many vaults and this one as a fraction of the table. Not async: the
  # ALTER TABLE locks `notes` until the sandbox rolls back.
  use Engram.DataCase, async: false

  alias Engram.Cache
  alias Engram.DataMigrations
  alias Engram.FieldCatalogHelpers
  alias Engram.Fixtures
  alias Engram.Notes
  alias Engram.Notes.FieldCatalog
  alias Engram.{QueryPlan, QueryRecorder}

  @moduletag timeout: 180_000

  @filler 400
  @trashed 100
  @real 20
  # Other tenants' vaults, each a copy of the big vault's filler: the table
  # is many vaults, as prod's is, not this one.
  @other_vaults 10

  setup do
    on_exit(fn ->
      Cache.clear_local(:note_split)
      DataMigrations.reset_cache()
    end)

    # Prod's key path (note_split done): lookups by id columns.
    :ok = DataMigrations.mark_done("note_split", 1)
    Cache.clear_local(:note_split)

    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, fk} = Engram.Crypto.dek_filter_key(user)
    # Root notes: the folder cascade decrypts only rows it cannot place.
    root = Engram.Crypto.hmac_field(fk, "")
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Big", Ecto.UUID.generate())

    real =
      for i <- 1..@real do
        {:ok, note} =
          Notes.upsert_note(
            user,
            vault,
            %{"path" => "F/n#{i}.md", "content" => "---\ntags: [a]\n---\nx"},
            actor: "api"
          )

        note
      end

    _ = FieldCatalogHelpers.write_indexed!(user, vault, "T.md", "---\nstatus: draft\n---\nbody")

    filler = fn attrs ->
      build(
        :note,
        [
          user: user,
          vault: vault,
          folder_hmac: root,
          basename_hmac: :crypto.strong_rand_bytes(32)
        ] ++ attrs
      )
    end

    live = for _ <- 1..@filler, do: filler.([])
    trashed = for _ <- 1..@trashed, do: filler.(deleted_at: DateTime.utc_now())
    Fixtures.insert_built!(live ++ trashed)
    Fixtures.copy_vault!(vault, @other_vaults)

    Repo.query!("ALTER TABLE notes ALTER COLUMN user_id SET (n_distinct = 40)")
    Repo.query!("ALTER TABLE notes ALTER COLUMN vault_id SET (n_distinct = 40)")
    Repo.query!("ANALYZE notes")

    %{user: user, vault: vault, ids: Enum.map(real, & &1.id)}
  end

  # The vault's live rows from `notes_user_vault_live`, nowhere else.
  defp assert_vault_live(%{custom: custom, generic: generic}) do
    for plan <- [custom, generic] do
      assert plan =~ "notes_user_vault_live", plan
      refute plan =~ "basename_hmac_index", plan
      refute plan =~ "Seq Scan on notes", plan
    end
  end

  # Every notes row by primary key: no vault- or user-leading index walk.
  defp assert_pkey_only(%{custom: custom, generic: generic}) do
    for plan <- [custom, generic] do
      assert plan =~ "notes_pkey", plan
      refute plan =~ ~r/Scan using (?!notes_pkey\b)\S+ on notes\b/, plan
      refute plan =~ ~r/Bitmap Index Scan on (?!notes_pkey\b)(idx_)?notes/, plan
      refute plan =~ "Seq Scan on notes", plan
    end
  end

  defp uncached(fun) do
    fn ->
      Cache.clear_local(:vault_scan)
      Cache.clear_local(:field_catalog)
      fun.()
    end
  end

  # The plans, custom and generic, read `index` and never scan `notes`.
  defp assert_index(%{custom: custom, generic: generic}, index) do
    for plan <- [custom, generic] do
      assert plan =~ index, plan
      refute plan =~ "Seq Scan on notes", plan
    end
  end

  # Any other vault index (`notes_recent_index` in prod, 2026-12-27) lacks
  # `folder_ref_id`, so the count fetches every live note's row: 13,711 pages
  # for 13,539 notes, up to the 5 s statement timeout on a cold cache.
  # `vacuumed!`: prod's heap is all-visible, a sandbox's never is.
  test "folder counts are an index-only scan of the reference index", %{user: u, vault: v} do
    QueryPlan.vacuumed!(["notes"])

    {_, queries} =
      QueryRecorder.record(fn ->
        Repo.with_tenant!(u.id, fn -> Notes.raw_folder_count_rows(u, v) end)
      end)

    me = self()

    assert [%{sql: sql, params: params}] =
             for(%{pid: ^me} = q <- queries, q.sql =~ ~r/GROUP BY \w+\."folder_ref_id"/, do: q)

    # The custom plan only: the statement is sent unnamed (`ExplicitReadsTest`).
    %{custom: plan} = QueryPlan.rls_plans(u.id, sql, params, bitmapscan: false)

    assert plan =~ ~r/Index Only Scan using notes_folder_ref_live(_id)? on notes/, plan
    refute plan =~ "notes_recent_index", plan
  end

  test "tag counts read notes_user_vault_live", %{user: u, vault: v} do
    plans =
      QueryPlan.after_runs(
        uncached(fn -> {:ok, _} = Notes.list_tags_with_counts(u, v) end),
        ~r/GROUP BY n0\."tags_hmac"/
      )

    assert_vault_live(plans)
  end

  test "the folder cascade's drift read is a page of notes_unresolved_folder", %{
    user: u,
    vault: v
  } do
    plans =
      QueryPlan.after_runs(
        fn -> {:ok, _} = Notes.scan_folders(u, v, ["F"]) end,
        ~r/octet_length\(.*\) > 16/
      )

    assert_index(plans, "notes_unresolved_folder")
  end

  test "get_note_meta_by_ids fetches each id by primary key", %{user: u, vault: v, ids: ids} do
    {_, queries} =
      QueryRecorder.record(fn ->
        {:ok, found} = Notes.get_note_meta_by_ids(u, v, ids)
        assert map_size(found) == @real
      end)

    me = self()

    [%{sql: sql, params: params}] =
      for %{pid: ^me} = q <- queries, q.sql =~ ~s(FROM "notes"), do: q

    # What each plan reads: the generic one keeps the keyless probe of a
    # vault whose stored path keys are still an address, and never runs it.
    plans = QueryPlan.rls_plans(u.id, sql, params)
    assert_pkey_only(Map.new(plans, fn {mode, plan} -> {mode, QueryPlan.executed(plan)} end))
  end

  test "get_note_meta_by_ids still drops trashed, foreign and malformed ids", ctx do
    %{user: u, vault: v, ids: [keep, gone | _]} = ctx
    :ok = Notes.delete_note(u, v, "F/n2.md")
    other = insert(:note, user: u, vault: insert(:vault, user: u))

    {:ok, found} = Notes.get_note_meta_by_ids(u, v, [keep, gone, other.id, "nope", keep])
    assert Map.keys(found) == [keep]
  end

  test "the field catalog reads its sample notes by primary key", %{user: u, vault: v} do
    plans =
      QueryPlan.after_runs(
        uncached(fn -> {:ok, [_ | _]} = FieldCatalog.list(u, v) end),
        ~r/unnest\(.*LEFT OUTER JOIN "note_bodies"/s
      )

    assert_pkey_only(plans)
  end

  # The new index must not take a key lookup's place: on a path lookup it is
  # a 16-byte vault walk next to the name's own index.
  test "a path lookup still reads the name key's index", %{user: u, vault: v} do
    %{custom: custom} =
      QueryPlan.after_runs(
        fn -> assert Notes.note_exists?(u, v, "F/n1.md") end,
        ~r/m\.name_key = \$/
      )

    assert custom =~ "notes_by_name_key_live", custom
    refute custom =~ "notes_user_vault_live", custom
  end
end
