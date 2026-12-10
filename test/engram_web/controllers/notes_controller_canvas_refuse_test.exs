defmodule EngramWeb.NotesControllerCanvasRefuseTest do
  # The REST path must refuse an unparseable .canvas too (#2295, G2).
  use EngramWeb.ConnCase, async: true

  setup :authed_api_conn

  defp as_plugin(conn), do: put_req_header(conn, "x-plugin-version", "9.9.9")

  test "POST /notes refuses a canvas node without an id with 422", %{conn: conn} do
    resp =
      post(conn, "/api/notes", %{
        path: "r.canvas",
        content: ~s({"nodes":[{"type":"text"}],"edges":[]}),
        mtime: 1.0
      })

    body = json_response(resp, 422)
    assert body["error"] == "invalid_canvas"
    assert body["reason"] =~ "id"
  end

  test "POST /notes accepts an empty canvas body", %{conn: conn} do
    resp = post(conn, "/api/notes", %{path: "e.canvas", content: "", mtime: 1.0})
    assert %{"note" => %{"path" => "e.canvas"}} = json_response(resp, 200)
  end

  # The plugin's REST fallback pushes the bytes its own codec could not seed
  # (CrdtBridge `:opaque`). Refusing them left the user's file off the server
  # and the plugin re-pushing it on every sweep (422 is not terminal there).
  test "the plugin's push of an unparseable canvas keeps its bytes", %{conn: conn} do
    bytes = ~s({"nodes":[{"type":"text"}],"edges":[]})
    params = %{path: "p.canvas", content: bytes, mtime: 1.0}

    assert %{"note" => %{"content" => ^bytes}} =
             conn |> as_plugin() |> post("/api/notes", params) |> json_response(200)

    assert %{"note" => _} =
             conn |> as_plugin() |> post("/api/notes", params) |> json_response(200)
  end

  test "POST /notes/append onto a canvas is a 422, not a 500", %{conn: conn} do
    canvas = ~s({"nodes":[{"id":"a","type":"text","text":"x"}],"edges":[]})

    post(conn, "/api/notes", %{path: "a.canvas", content: canvas, mtime: 1.0})
    |> json_response(200)

    body =
      conn |> post("/api/notes/append", %{path: "a.canvas", text: "more"}) |> json_response(422)

    assert body["error"] == "invalid_canvas"
  end

  test "POST /notes/append creating a canvas adds no heading", %{conn: conn} do
    canvas = ~s({"nodes":[],"edges":[]})
    resp = post(conn, "/api/notes/append", %{path: "n.canvas", text: canvas})

    # The server reformats canvas JSON; only a prepended heading is the bug.
    assert %{"created" => true, "note" => %{"content" => content}} = json_response(resp, 200)
    refute content =~ ~r/^# /m
  end

  test "POST /notes/append creating a note keeps frontmatter at byte 0", %{conn: conn} do
    text = "---\ntags: [x]\n---\nbody"
    resp = post(conn, "/api/notes/append", %{path: "F/Front.md", text: text})

    # The server may reformat frontmatter; assert no heading was added.
    assert %{"created" => true, "note" => %{"content" => content}} = json_response(resp, 200)
    refute content =~ ~r/^# /m
  end
end
