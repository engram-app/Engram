defmodule EngramWeb.NotesNonVaultPathTest do
  @moduledoc """
  REST note writes (the plugin's REST fallback, the web app, API keys) refuse
  a path outside the vault with 422 `{"error": "invalid_path"}`. Released
  plugins (1.39-1.41) retry a 422 a few times and then drop it, and none of
  their 422 branches touches the local file; a 409 or a 200 with a different
  `note.path` would have (conflict handling, or a local rename to the server's
  path). Vectors: `Engram.Test.NonVaultPaths`.
  """
  use EngramWeb.ConnCase, async: true

  alias Engram.Test.NonVaultPaths

  setup :authed_api_conn

  defp as_plugin(conn), do: put_req_header(conn, "x-plugin-version", "1.41.4")

  test "POST /notes answers 422 invalid_path and stores nothing", %{conn: conn} do
    for conn <- [conn, as_plugin(conn)], path <- NonVaultPaths.rejected() do
      resp = post(conn, "/api/notes", %{path: path, content: "x", mtime: 1.0})
      assert json_response(resp, 422) == %{"error" => "invalid_path"}, inspect(path)
    end

    # The sanitized form the old server stored must not exist either.
    assert conn |> get("/api/notes/file/Users/a/n.md") |> response(404)
  end

  test "POST /notes keeps vault names, ':' mid-name and scheme-word titles", %{conn: conn} do
    for {input, stored} <- NonVaultPaths.allowed() do
      resp = post(conn, "/api/notes", %{path: input, content: "x", mtime: 1.0})
      assert %{"note" => %{"path" => ^stored}} = json_response(resp, 200)
    end
  end

  test "POST /notes/rename answers 422 invalid_path and leaves the note", %{conn: conn} do
    post(conn, "/api/notes", %{path: "stay.md", content: "x", mtime: 1.0}) |> json_response(200)

    for path <- NonVaultPaths.rejected() do
      resp = post(conn, "/api/notes/rename", %{old_path: "stay.md", new_path: path})
      assert json_response(resp, 422) == %{"error" => "invalid_path"}, inspect(path)
    end

    assert conn |> get("/api/notes/stay.md") |> json_response(200)
  end

  test "POST /notes/append as a create answers 422 invalid_path", %{conn: conn} do
    for path <- NonVaultPaths.rejected() do
      resp = post(conn, "/api/notes/append", %{path: path, text: "x"})
      assert json_response(resp, 422) == %{"error" => "invalid_path"}, inspect(path)
    end
  end
end
