defmodule Engram.Notes.KeylessBatchReadsTest do
  # Guard: every multi-path read and claim check finds a KEYLESS live note
  # (no `path_hmac`, release N's write shape) once names are the only address
  # (`Location.names_only?/0`), in a vault with no moved folder. There
  # `Location.named?/2` is the moved-folder probe alone (false), and a caller
  # that keyed the rows it found by `path_hmac` answered "not found" for
  # every keyless note (staging: 434 of 434 via MCP get_notes).
  use EngramWeb.ConnCase, async: false

  alias Engram.{Fixtures, KeylessNotes, Notes, Repo, ServiceConfig}
  alias Engram.Notes.Location

  @keyed ["K/k1.md", "k2.md"]
  @keyless ["A/n1.md", "B/C/n2.md", "root.md", "K/n3.md"]

  setup %{conn: conn} do
    EngramWeb.RateLimiter.reset_buckets!()
    {:ok, user} = Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Keyless", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)

    keyed = Map.new(@keyed, &{&1, mk(user, vault, &1).id})

    :ok = KeylessNotes.install_shape!()
    :ok = Fixtures.name_live_index!()
    :ok = ServiceConfig.put_override(:path_write_gate, true)
    assert Location.names_only?()

    keyless =
      Map.new(@keyless, fn path ->
        id = mk(user, vault, path).id
        :ok = KeylessNotes.keyless!(id)
        {path, id}
      end)

    for {_path, id} <- keyless do
      assert %{rows: [[nil]]} =
               Repo.query!("SELECT path_hmac FROM notes WHERE id = $1", [Ecto.UUID.dump!(id)])
    end

    # The bug's condition: no moved folder, so `named?` is false.
    refute Location.named?(user.id, vault.id)

    %{
      conn: put_req_header(conn, "authorization", "Bearer #{api_key}"),
      user: user,
      vault: vault,
      ids: Map.merge(keyed, keyless)
    }
  end

  defp mk(u, v, path) do
    {:ok, n} = Notes.upsert_note(u, v, %{"path" => path, "content" => "# #{path}"}, actor: "api")
    n
  end

  defp within(u, v, paths, budget) do
    for {p, fetch} <- Notes.get_notes_within(u, v, paths, budget), into: %{} do
      {p, fetch.()}
    end
  end

  test "get_notes_within finds every keyed and keyless path with its id", ctx do
    %{user: u, vault: v, ids: ids} = ctx
    got = within(u, v, Map.keys(ids) ++ ["nope.md"], 10_000_000)

    for {path, id} <- ids do
      assert %{id: ^id, path: ^path} = got[path], "#{path}: #{inspect(got[path])}"
    end

    assert got["nope.md"] == nil
  end

  test "get_notes_within past the budget cut still finds keyless notes", ctx do
    %{user: u, vault: v, ids: ids} = ctx
    # A small budget: the first statement reads a prefix, the greedy pass
    # (`past_the_cut`) the rest. Each note is found, read or over budget.
    got = within(u, v, Map.keys(ids), 1)

    for {path, id} <- ids do
      assert match?(%{id: ^id}, got[path]) or got[path] == :over_budget,
             "#{path}: #{inspect(got[path])}"
    end
  end

  test "MCP get_notes finds every keyed and keyless path", ctx do
    %{conn: conn, vault: v, ids: ids} = ctx
    paths = Map.keys(ids)

    body =
      conn
      |> call_tool("get_notes", %{"vault_id" => v.id, "paths" => paths})
      |> json_response(200)

    refute body["result"]["isError"], inspect(body)
    notes = body["result"]["structuredContent"]["notes"]

    for path <- paths do
      n = Enum.find(notes, &(&1["path"] == path))
      assert n["found"] != false and n["content"] =~ path, "#{path}: #{inspect(n)}"
    end
  end

  test "note_ids_for_paths finds every keyed and keyless path", ctx do
    %{user: u, vault: v, ids: ids} = ctx
    assert Notes.note_ids_for_paths(u, v, Map.keys(ids)) == ids
  end

  test "rename and relocate claim checks see a keyless holder", ctx do
    %{user: u, vault: v, ids: ids} = ctx
    # Onto a keyless note's path: refused, not a second note at one path.
    assert {:error, :conflict} = Notes.rename_note(u, v, "K/k1.md", "A/n1.md")

    assert {:error, :id_conflict, _} =
             Notes.genesis_crdt_note(u, v, ids["k2.md"], "B/C/n2.md")

    # A create retried at a keyless note's own path: idempotent, not a move.
    id = ids["K/n3.md"]
    assert {:ok, %{id: ^id, path: "K/n3.md"}} = Notes.genesis_crdt_note(u, v, id, "K/n3.md")

    # From a keyless note's path: found and moved.
    assert {:ok, _} = Notes.rename_note(u, v, "root.md", "A/moved.md")
    assert %{"A/moved.md" => id} = Notes.note_ids_for_paths(u, v, ["A/moved.md"])
    assert id == ids["root.md"]
  end
end
