defmodule Engram.VaultTreePlanTest do
  # Every statement of the paged tree reads (`Engram.VaultTree`) is an index
  # range of about a page: what it reads must not grow with the vault. The
  # whole-vault read it replaces took 2 GB tasks down (prod 2026-12-23, a
  # vault of 64,000 folders).
  #
  # Not async: ALTER TABLE, CLUSTER and the role drop.
  use Engram.DataCase, async: false

  alias Engram.{Crypto, Notes, QueryPlan, QueryRecorder, Repo, VaultTree}
  alias Engram.Folders.Rows

  @limit 20

  setup do
    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    # One folder with many children beside ones with few, and dead rows.
    paths = for(i <- 1..1_500, do: "Big/S#{i}") ++ for i <- 1..300, do: "F#{i}/x"
    {:ok, ids} = Repo.with_tenant!(user.id, fn -> Rows.ensure_all(user, vault.id, paths) end)

    for i <- 1..60,
        do:
          {:ok, _} =
            Notes.upsert_note(
              user,
              vault,
              %{"path" => "F#{i}/n.md", "content" => "x", "mtime" => 1.0},
              actor: "api"
            )

    for table <- ~w(folders notes attachments),
        column <- ~w(vault_id user_id),
        do: Repo.query!("ALTER TABLE #{table} ALTER COLUMN #{column} SET (n_distinct = 40)")

    Repo.query!("ALTER TABLE folders ALTER COLUMN parent_id SET (n_distinct = -0.29)")
    for table <- ~w(folders notes attachments), do: QueryPlan.fresh!(table)
    %{user: user, vault: vault, ids: ids}
  end

  # The plans of every tree statement `fun` runs, custom and generic.
  defp plans(user, fun) do
    {result, queries} = QueryRecorder.record(fun)
    me = self()

    plans =
      for %{sql: sql, params: params, pid: ^me} <- queries,
          sql =~ ~r/FROM "(folders|notes|attachments)"/,
          {_, plan} <- QueryPlan.rls_plans(user.id, sql, params, bitmapscan: false, sort: false),
          do: {sql, plan}

    assert plans != []
    {result, plans}
  end

  defp assert_bounded({sql, plan}) do
    why = "#{sql}\n#{plan}"
    refute plan =~ "Seq Scan", why

    # Rows read and thrown away are work the page size does not bound.
    removed =
      ~r/Rows Removed by [^:]+: (\d+)/
      |> Regex.scan(plan)
      |> Enum.map(fn [_, n] -> String.to_integer(n) end)
      |> Enum.sum()

    assert removed <= @limit, why
    # At worst a heap page a row, and the index above it.
    assert QueryPlan.buffers(plan) <= 3 * @limit + 20, why
  end

  defp next({:ok, body}), do: body |> IO.iodata_to_binary() |> Jason.decode!() |> Map.get("next")

  test "the walk reads a page of rows at every position", %{user: u, vault: v} do
    {reply, first} = plans(u, fn -> VaultTree.page(u, v, nil, limit: @limit) end)
    {_, second} = plans(u, fn -> VaultTree.page(u, v, next(reply), limit: @limit) end)
    for plan <- first ++ second, do: assert_bounded(plan)

    # The files leg: the cursor of the first page that holds a note.
    cursor = before_files(u, v, next(reply))
    {_, files} = plans(u, fn -> VaultTree.page(u, v, cursor, limit: @limit) end)
    assert Enum.any?(files, fn {sql, _} -> sql =~ ~s(FROM "notes") end)
    for plan <- files, do: assert_bounded(plan)
  end

  defp before_files(user, vault, cursor) do
    refute is_nil(cursor), "the walk ended with no note"

    if files?(VaultTree.page(user, vault, cursor, limit: @limit)),
      do: cursor,
      else: before_files(user, vault, next(VaultTree.page(user, vault, cursor, limit: @limit)))
  end

  defp files?({:ok, body}),
    do: body |> IO.iodata_to_binary() |> Jason.decode!() |> Map.get("notes") != []

  test "the changes read a page from the middle of the feed", %{user: u, vault: v} do
    for since <- [0, 5, 30] do
      {_, plans} = plans(u, fn -> VaultTree.changes(u, v, since, nil, limit: @limit) end)
      assert length(plans) == 6
      for plan <- plans, do: assert_bounded(plan)
    end
  end

  test "children read their own folder, not a big sibling's", %{user: u, vault: v, ids: ids} do
    small = for i <- 1..10, do: parent(u, ids["F#{i}/x"])
    big = parent(u, ids["Big/S1"])

    for ids <- [[nil], small, [big], [big | small]] do
      {reply, plans} = plans(u, fn -> VaultTree.children(u, v, ids, nil, limit: @limit) end)
      for plan <- plans, do: assert_bounded(plan)

      if cursor = next(reply) do
        {_, plans} = plans(u, fn -> VaultTree.children(u, v, ids, cursor, limit: @limit) end)
        for plan <- plans, do: assert_bounded(plan)
      end
    end
  end

  # Prod 2026-12-25: with nothing at the top of the vault to fill a page, the
  # read walked every user's attachments by id (5 s, a 503).
  test "the top level reads this vault's rows, not every user's", %{user: other, vault: big} do
    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    {:ok, _} =
      Repo.with_tenant!(user.id, fn -> Rows.ensure_all(user, vault.id, ["Mine/a", "Also"]) end)

    mine = insert(:attachment, user: user, vault: vault)

    row =
      mine
      |> Map.take(Engram.Attachments.Attachment.__schema__(:fields))
      |> Map.merge(%{user_id: other.id, vault_id: big.id})

    rows =
      for i <- 1..2_000,
          do: %{row | id: Ecto.UUID.generate(), seq: i, path_hmac: :crypto.strong_rand_bytes(32)}

    for rows <- Enum.chunk_every(rows, 500),
        do: Repo.insert_all(Engram.Attachments.Attachment, rows, skip_tenant_check: true)

    for table <- ~w(folders attachments), do: QueryPlan.fresh!(table)

    {{:ok, _}, plans} =
      plans(user, fn -> VaultTree.children(user, vault, [nil], nil, limit: @limit) end)

    for table <- ~w(folders attachments),
        do: assert(Enum.any?(plans, fn {sql, _} -> sql =~ ~s(FROM "#{table}") end))

    for plan <- plans, do: assert_bounded(plan)
  end

  # Ids are time ordered, so past an old vault's last row sit only newer
  # tenants' rows; and with few folders in use, a primary-key walk looks cheap.
  test "where a big vault's rows end, no read goes on", %{user: u, vault: v, ids: ids} do
    for t <- 1..10 do
      {:ok, other} = Crypto.ensure_user_dek(insert(:user))
      theirs = insert(:vault, user: other)
      paths = for i <- 1..200, do: "T#{t}-#{i}"
      {:ok, _} = Repo.with_tenant!(other.id, fn -> Rows.ensure_all(other, theirs.id, paths) end)
    end

    real_shares!("folders")
    walk = ends(u, &VaultTree.page(u, v, &1, limit: @limit), 5)

    pics = ids["Big/S1"]
    file = insert(:attachment, user: u, vault: v)

    row =
      file
      |> Map.take(Engram.Attachments.Attachment.__schema__(:fields))
      |> Map.put(:folder_ref_id, pics)

    rows =
      for i <- 1..1_500,
          do: %{row | id: UUIDv7.generate(), seq: i, path_hmac: :crypto.strong_rand_bytes(32)}

    for rows <- Enum.chunk_every(rows, 500),
        do: Repo.insert_all(Engram.Attachments.Attachment, rows, skip_tenant_check: true)

    real_shares!("attachments")
    root = ends(u, &VaultTree.children(u, v, [nil], &1, limit: @limit), 1)
    folder = ends(u, &VaultTree.children(u, v, [pics], &1, limit: @limit), 1)

    assert %{walk: walk, root: root, folder: folder} == %{walk: [], root: [], folder: []}
  end

  # The setup's fixed 40 hides a vault that holds half the table.
  defp real_shares!(table) do
    for column <- ~w(vault_id user_id),
        do: Repo.query!("ALTER TABLE #{table} ALTER COLUMN #{column} RESET (n_distinct)")

    QueryPlan.fresh!(table)
  end

  # What the last `n` pages of `read` do past their bound.
  defp ends(user, read, n) do
    for cursor <- cursors(read, n),
        {_, plans} = plans(user, fn -> read.(cursor) end),
        plan <- plans,
        reason = unbounded(plan),
        uniq: true,
        do: reason
  end

  defp unbounded(plan) do
    assert_bounded(plan)
    nil
  rescue
    e in ExUnit.AssertionError ->
      ~r/using \w+|Rows Removed by Filter: \d+/ |> Regex.scan(e.message) |> List.flatten()
  end

  defp cursors(read, n) do
    nil
    |> Stream.unfold(fn
      :done -> nil
      cursor -> {cursor, next(read.(cursor)) || :done}
    end)
    |> Enum.take(-n)
  end

  defp parent(user, id),
    do:
      Repo.with_tenant!(user.id, fn ->
        Repo.one!(from(f in Engram.Folders.Folder, where: f.id == ^id, select: f.parent_id))
      end)
end
