defmodule Engram.MCP.NewPropertiesTest do
  use Engram.DataCase, async: false

  import Engram.FieldCatalogHelpers

  alias Engram.MCP.NewProperties
  alias Engram.{QueryPlan, QueryRecorder, Repo}

  test "a fixed set of values is one where half the uses are repeats" do
    assert NewProperties.fixed_set?([7, 6, 1, 1, 1])
    assert NewProperties.fixed_set?([2, 1, 1])
    refute NewProperties.fixed_set?([2, 1, 1, 1])
    refute NewProperties.fixed_set?([1, 1, 1])
    refute NewProperties.fixed_set?([])
  end

  test "spellings" do
    assert "tax" in NewProperties.spellings("taxes")
    assert "repo" in NewProperties.spellings("Repos")
    assert "category" in NewProperties.spellings("categories")
    assert "due-date" in NewProperties.spellings("due_date")
    assert "due date" in NewProperties.spellings("Due-Dates")
    refute "a" in NewProperties.spellings("as")
    refute "status" in NewProperties.spellings("status")
  end

  # As prod runs it (engram_app, under RLS): every read of `note_attrs` keys
  # the property, so a save never walks the vault's rows.
  test "every read of note_attrs is a probe of one property" do
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "V", Ecto.UUID.generate())

    for i <- 1..40 do
      write_indexed!(user, vault, "n#{i}.md", "---\nstatus: s#{rem(i, 4)}\nk#{i}: v#{i}\n---\nx")
    end

    user = Repo.get!(Engram.Accounts.User, user.id)
    for t <- ~w(note_attrs notes), do: QueryPlan.fresh!(t)
    content = "---\nstatus: other\nnew: x\n---\nx"

    {text, queries} =
      QueryRecorder.record(fn ->
        Repo.with_tenant!(user.id, fn -> NewProperties.text(user, vault, "a.md", content) end)
      end)

    assert text =~ "`status: other`. In use:"
    me = self()

    probes =
      for %{sql: s, params: p, pid: ^me} <- queries, s =~ "unnest", s =~ "note_attrs", do: {s, p}

    assert length(probes) >= 3

    for {sql, params} <- probes do
      plan = QueryPlan.rls_plans(user.id, sql, params).custom
      refute plan =~ "Seq Scan on note_attrs", plan
      refute plan =~ "hashed SubPlan", plan

      for cond <-
            Regex.scan(~r/on note_attrs .*\n\s*Index Cond: (.*)/, plan, capture: :all_but_first) do
        assert hd(cond) =~ "key_id", plan
      end
    end
  end

  describe "one save" do
    setup do
      {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
      {:ok, vault, _} = Engram.Vaults.register_vault(user, "V", Ecto.UUID.generate())
      %{user: Repo.get!(Engram.Accounts.User, user.id), vault: vault}
    end

    defp new(ctx, frontmatter) do
      content = "---\n#{frontmatter}\n---\nx"

      Repo.with_tenant!(ctx.user.id, fn ->
        NewProperties.text(ctx.user, ctx.vault, "S/new.md", content)
      end)
    end

    test "costs in line with its tags, not with their square", ctx do
      write_indexed!(ctx.user, ctx.vault, "S/a.md", "---\ntags: [tax]\n---\nx")

      work = fn n ->
        {:reductions, before} = Process.info(self(), :reductions)
        new(ctx, "tags: [#{Enum.map_join(1..n, ", ", &"t#{&1}x")}]")
        {:reductions, later} = Process.info(self(), :reductions)
        later - before
      end

      work.(10)
      {few, many} = {work.(250), work.(2_000)}
      assert many < 16 * few
    end

    test "names a property as the note writes it", ctx do
      write_indexed!(ctx.user, ctx.vault, "S/a.md", "---\nstatus: a\n---\nx")
      text = new(ctx, "date: 2026-12-26")
      assert text =~ "property `date`"
      refute text =~ "created"
    end

    test "a popular value still counts among many one-off spellings", ctx do
      for i <- 1..30 do
        write_indexed!(ctx.user, ctx.vault, "S/d#{i}.md", "---\nstatus: done\n---\nx")
      end

      for i <- 1..11 do
        write_indexed!(ctx.user, ctx.vault, "S/o#{i}.md", "---\nstatus: odd#{i}\n---\nx")
      end

      assert new(ctx, "status: finished") =~ "In use: done"
    end

    test "a trashed note's values are no longer in use", ctx do
      for i <- 1..3 do
        write_indexed!(ctx.user, ctx.vault, "S/n#{i}.md", "---\nstatus: gone\n---\nx")
      end

      assert new(ctx, "status: other") =~ "In use: gone"
      for i <- 1..3, do: :ok = Engram.Notes.delete_note(ctx.user, ctx.vault, "S/n#{i}.md")
      refute (new(ctx, "status: other") || "") =~ "gone"
    end

    test "of two names for one property, the one whose value is kept", ctx do
      for i <- 1..3 do
        write_indexed!(ctx.user, ctx.vault, "S/n#{i}.md", "---\nsource: web\n---\nx")
      end

      text = new(ctx, "source: A\nresource: B")
      assert text =~ "`source: A`"
      refute text =~ "resource: A"
    end

    test "runs as many statements for many new names and values as for one", ctx do
      for i <- 1..4 do
        write_indexed!(
          ctx.user,
          ctx.vault,
          "S/n#{i}.md",
          "---\nstatus: open\nkind: lab\narea: home\n---\nx"
        )
      end

      me = self()

      count = fn frontmatter ->
        {text, queries} = QueryRecorder.record(fn -> new(ctx, frontmatter) end)
        assert text =~ "New in this vault"
        Enum.count(queries, &(&1.pid == me))
      end

      one = "status: opened\nfresh: x"

      many =
        "status: opened\nkind: [labs, l2, l3, l4, l5]\narea: [homes, h2, h3, h4, h5]\n" <>
          Enum.map_join(1..5, "\n", &"fresh#{&1}: x")

      count.(one)
      assert count.(many) == count.(one)
    end
  end

  test "of_notes finds its rows by note, never by vault" do
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "V", Ecto.UUID.generate())

    notes =
      for i <- 1..60 do
        content = "---\nstatus: s#{rem(i, 4)}\nk: v#{i}\n---\nx"
        write_indexed!(user, vault, "n#{i}.md", content)
      end

    user = Repo.get!(Engram.Accounts.User, user.id)
    for t <- ~w(note_attrs notes), do: QueryPlan.fresh!(t)
    ids = notes |> Enum.take(2) |> Enum.map(& &1.id)

    {_, queries} =
      QueryRecorder.record(fn -> Engram.Notes.FieldCatalog.of_notes(user, vault, ids, 8) end)

    reads = for %{sql: s, params: p} <- queries, s =~ "note_attrs", do: {s, p}
    assert length(reads) == 2

    for {sql, params} <- reads do
      plan = QueryPlan.rls_plans(user.id, sql, params).custom
      assert plan =~ ~r/Index Cond: \(\(?note_id = ANY/, plan
      refute plan =~ ~r/on note_attrs.*\n\s*Index Cond: .*vault_id/, plan
    end
  end
end
