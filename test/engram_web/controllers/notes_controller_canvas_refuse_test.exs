defmodule EngramWeb.NotesControllerCanvasRefuseTest do
  # The REST path must refuse an unparseable .canvas too (#2295, G2).
  use EngramWeb.ConnCase, async: true

  setup :authed_api_conn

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
end
