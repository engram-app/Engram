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
end
