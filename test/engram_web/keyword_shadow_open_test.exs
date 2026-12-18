defmodule EngramWeb.KeywordShadowOpenTest do
  @moduledoc """
  Every server-visible note open feeds the shadow compare's implied
  relevance (`Engram.KeywordStore.Shadow.Opens`): REST GET by path, REST GET
  by id (the web app's note fetch) and MCP get_notes. A read whose user has
  no recent compare is untouched.
  """
  # Not async: the telemetry handler sees every test's events.
  use EngramWeb.ConnCase, async: false

  alias Engram.KeywordStore.Shadow.Opens

  @open_event [:engram, :search, :keyword_shadow_open]

  setup :authed_api_conn

  setup %{user: user, vault: vault} do
    {:ok, note} =
      Engram.Notes.upsert_note(user, vault, %{"path" => "Iron.md", "content" => "# Iron"},
        actor: "api"
      )

    ref = :telemetry_test.attach_event_handlers(self(), [@open_event])
    on_exit(fn -> :telemetry.detach(ref) end)
    %{note: note, ref: ref}
  end

  defp record!(user, note), do: :ok = Opens.record(user.id, [note.id], [Ecto.UUID.generate()])

  test "REST GET by id (the web app's note fetch)", %{
    conn: conn,
    user: user,
    note: note,
    ref: ref
  } do
    record!(user, note)
    assert %{"id" => _} = conn |> get(~p"/api/notes/by-id/#{note.id}") |> json_response(200)

    assert_received {@open_event, ^ref, %{tantivy_rank: 1, sparse_rank: 11},
                     %{found_by: :tantivy}}
  end

  test "REST GET by path", %{conn: conn, user: user, note: note, ref: ref} do
    record!(user, note)
    assert %{"path" => "Iron.md"} = conn |> get("/api/notes/Iron.md") |> json_response(200)
    assert_received {@open_event, ^ref, %{tantivy_rank: 1}, %{found_by: :tantivy}}
  end

  test "MCP get_notes", %{conn: conn, user: user, note: note, ref: ref} do
    record!(user, note)
    body = conn |> call_tool("get_notes", %{"paths" => ["Iron.md"]}) |> json_response(200)
    refute body["result"]["isError"], inspect(body)
    assert_received {@open_event, ^ref, %{tantivy_rank: 1}, %{found_by: :tantivy}}
  end

  test "no recent compare: the read is served and nothing is emitted",
       %{conn: conn, note: note, ref: ref} do
    assert %{"id" => _} = conn |> get(~p"/api/notes/by-id/#{note.id}") |> json_response(200)
    refute_received {@open_event, ^ref, _, _}
  end
end
