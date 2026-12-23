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

  # A note get_notes leaves out for the call's byte budget was not opened:
  # only the note whose content came back is ranked.
  test "MCP get_notes: a note cut for the byte budget is not an open",
       %{conn: conn, user: user, vault: vault, ref: ref} do
    big = String.duplicate("x", div(Engram.MCP.Handlers.get_notes_budget(), 2) + 1)

    [b1, b2] =
      for p <- ["B1.md", "B2.md"] do
        {:ok, n} =
          Engram.Notes.upsert_note(user, vault, %{"path" => p, "content" => big}, actor: "api")

        n
      end

    :ok = Opens.record(user.id, [b1.id, b2.id], [])

    # Over the wire: the conn loads the user with the DEK the upserts made
    # (the setup's `user` struct predates it, so a direct handler call finds
    # no note). "x" compresses, so the stored-size cut keeps both and the
    # render loop's plaintext budget is what leaves B2 out.
    body =
      conn
      |> call_tool("get_notes", %{"paths" => ["B1.md", "B2.md"], "format" => "json"})
      |> json_response(200)

    assert %{"notes" => [first, second]} = body["result"]["structuredContent"], inspect(body)

    assert first["content"] == big
    refute Map.has_key?(second, "content")
    assert_received {@open_event, ^ref, %{tantivy_rank: 1}, _}
    refute_received {@open_event, ^ref, _, _}
  end

  test "no recent compare: the read is served and nothing is emitted",
       %{conn: conn, note: note, ref: ref} do
    assert %{"id" => _} = conn |> get(~p"/api/notes/by-id/#{note.id}") |> json_response(200)
    refute_received {@open_event, ^ref, _, _}
  end
end
