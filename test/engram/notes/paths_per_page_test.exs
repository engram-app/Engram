defmodule Engram.Notes.PathsPerPageTest do
  # A note that stores no path is shown where its folder row and name put it.
  # A read of several notes walks the folders once for all of them (#3202).
  # async: false: service-config overrides and query telemetry are global.
  use Engram.DataCase, async: false

  alias Engram.{Fixtures, Folders, KeylessNotes, Notes, QueryRecorder, Vaults}

  setup do
    :ok = KeylessNotes.install_shape!()
    :ok = Engram.ServiceConfig.put_override(:path_write_gate, true)
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "notes_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "Paths", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp write!(u, v, path) do
    {:ok, note} =
      Notes.upsert_note(u, v, %{"path" => path, "content" => "# #{path}"}, actor: "api")

    note
  end

  defp record(fun) do
    Engram.DataCase.clear_request_caches()
    fun.()
    {result, queries} = QueryRecorder.record(fun)
    {result, Enum.reject(queries, &(&1.source == "tenant_exit_sandbox"))}
  end

  defp walks(queries), do: Enum.count(queries, &(&1.source == "folder_up"))

  defp feed(u, v), do: Notes.list_changes_by_seq(u, v, 0, limit: 500)

  defp get_notes(u, v, paths) do
    {:ok, _text, result} = Engram.MCP.Handlers.handle("read_notes", u, v, %{"paths" => paths})
    result
  end

  # Notes `from..to`, ten to a folder.
  defp write_range!(u, v, range),
    do: for(i <- range, do: write!(u, v, "D#{div(i, 10)}/n#{i}.md"))

  test "the catch-up feed with content walks the folders once, whatever the page holds",
       %{user: u, vault: v} do
    counts =
      for {from, to} <- [{1, 1}, {2, 50}, {51, 500}] do
        write_range!(u, v, from..to)
        {{:ok, %{changes: changes}}, queries} = record(fn -> feed(u, v) end)

        assert length(changes) == to
        assert Enum.all?(changes, &(&1.path =~ ~r"^D\d+/n\d+\.md$"))
        assert walks(queries) == 1, "#{to} notes: #{walks(queries)} walks"
        {to, length(queries)}
      end

    # The one thing that still grows: stale text is resolved 50 notes at a time.
    [{_, one} | _] = counts

    for {n, total} <- counts,
        do: assert(total == one + 4 * (div(n + 49, 50) - 1), "#{n}: #{total}")
  end

  test "read_notes costs the same statements for 1 path and for 20", %{user: u, vault: v} do
    write_range!(u, v, 1..20)
    path = fn i -> "D#{div(i, 10)}/n#{i}.md" end

    {_, one} = record(fn -> get_notes(u, v, [path.(1)]) end)
    {_, twenty} = record(fn -> get_notes(u, v, Enum.map(1..20, path)) end)

    assert length(twenty) == length(one), QueryRecorder.format(twenty)
  end

  # Runs `fun` once, right after this process's first statement matching `sql`.
  defp once_after(sql, fun) do
    me = self()
    ref = "paths-#{System.unique_integer()}"

    :ok =
      :telemetry.attach(
        ref,
        [:engram, :repo, :query],
        fn _, _, %{query: query}, _ ->
          if self() == me and query =~ sql and is_nil(Process.put(:once_after, true)), do: fun.()
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(ref) end)
  end

  describe "a names ledger reopened between the page's two checks" do
    setup %{user: u, vault: v} do
      # Names only for the page statement: it drops the keyless probe.
      :ok = Engram.ServiceConfig.put_override(:path_contracted, true)
      note = write!(u, v, "F/in.md")
      :ok = KeylessNotes.keyless!(note.id)
      :ok
    end

    defp reopen! do
      :ok = Engram.ServiceConfig.put_override(:path_contracted, false)
      :ok = Engram.ServiceConfig.put_override(:name_reads_ledger, :read)
    end

    test "the feed still serves the path", %{user: u, vault: v} do
      once_after("notes_cascaded", &reopen!/0)

      assert {:ok, %{changes: [%{path: "F/in.md"}]}} = feed(u, v)
      assert Process.get(:once_after), "the reopen never ran"
    end

    test "recent notes still carry the path", %{user: u, vault: v} do
      once_after("notes_cascaded", &reopen!/0)

      assert {:ok, [%{path: "F/in.md"}]} = Notes.list_recent_notes(u, v, 10)
      assert Process.get(:once_after), "the reopen never ran"
    end
  end

  # The page's path is reused for a row re-read for stale text only while the
  # note is where the page saw it.
  for {what, to} <- [{"moved", "G/e.md"}, {"renamed", "F/other.md"}] do
    test "a note #{what} between the page read and the re-read is served at its new path",
         %{user: u, vault: v} do
      # An empty body is read again after the page.
      {:ok, _} = Notes.upsert_note(u, v, %{"path" => "F/e.md", "content" => ""}, actor: "api")

      Application.put_env(:engram, :checkpoint_interleave_hook, fn
        :feed_after_page_read -> {:ok, _} = Notes.rename_note(u, v, "F/e.md", unquote(to))
        _ -> :ok
      end)

      on_exit(fn -> Application.delete_env(:engram, :checkpoint_interleave_hook) end)

      assert {:ok, %{changes: [%{path: unquote(to)}]}} = feed(u, v)
    end
  end

  describe "what is served does not change" do
    setup %{user: u, vault: v} do
      write!(u, v, "root.md")
      write!(u, v, "F/in.md")
      write!(u, v, "Old/moved.md")
      write!(u, v, "F/trashed.md")
      {:ok, _} = Folders.rename(u, v, "Old", "New")
      :ok = Notes.delete_note(u, v, "F/trashed.md")

      v1 = Fixtures.insert_note!(u, v, %{path: "F/v1.md", content: "old format"})
      :ok = Fixtures.name_notes!(u, v)
      :ok = KeylessNotes.keyless!(v1.id)
      assert Fixtures.raw_note!(v1.id).dek_version == 1
      :ok
    end

    @live ["F/in.md", "F/v1.md", "New/moved.md", "root.md"]

    test "the feed: root, folder, moved folder, trashed, old format", %{user: u, vault: v} do
      {:ok, %{changes: changes}} = feed(u, v)
      {gone, live} = Enum.split_with(changes, & &1.deleted)

      assert live |> Enum.map(& &1.path) |> Enum.sort() == @live
      assert Enum.map(gone, & &1.path) == ["F/trashed.md"]
      assert Enum.find(live, &(&1.path == "F/v1.md")).content == "old format"
    end

    test "read_notes: the same paths", %{user: u, vault: v} do
      %{"notes" => notes} = get_notes(u, v, @live ++ ["F/trashed.md"])
      {found, missing} = Enum.split_with(notes, & &1["found"])

      assert found |> Enum.map(& &1["path"]) |> Enum.sort() == @live
      assert Enum.map(missing, & &1["path"]) == ["F/trashed.md"]
      assert Enum.find(found, &(&1["path"] == "F/v1.md"))["content"] == "old format"
    end

    # Unchanged by this: the row is served with no path, the others whole.
    test "a row whose name does not open", %{user: u, vault: v} do
      bad = write!(u, v, "F/bad.md")

      Engram.Repo.query!(
        "UPDATE notes SET name_ciphertext = decode(repeat('00', 32), 'hex') WHERE id = $1",
        [Ecto.UUID.dump!(bad.id)]
      )

      {:ok, %{changes: changes}} = feed(u, v)
      {blank, shown} = Enum.split_with(changes, &is_nil(&1.path))

      assert Enum.map(blank, & &1.id) == [bad.id]
      assert shown |> Enum.map(& &1.path) |> Enum.sort() == Enum.sort(["F/trashed.md" | @live])
      assert inspect(get_notes(u, v, ["F/bad.md", "F/in.md"])) =~ "F/in.md"
    end
  end

  @tag :bench
  test "a 500-note page", %{user: u, vault: v} do
    write_range!(u, v, 1..500)
    {_, queries} = record(fn -> feed(u, v) end)
    times = for _ <- 1..5, do: elem(:timer.tc(fn -> feed(u, v) end), 0)

    IO.puts(
      "BENCH feed 500: #{length(queries)} statements, #{walks(queries)} walks, " <>
        "median #{div(Enum.at(Enum.sort(times), 2), 1000)} ms"
    )
  end
end
