defmodule EngramWeb.MuseChallengeTest do
  # async: false: mutates the global :muse_challenge app env.
  use EngramWeb.ConnCase, async: false

  @path "/.well-known/muse-challenge/"

  setup do
    prev = Application.get_env(:engram, :muse_challenge)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:engram, :muse_challenge, prev),
        else: Application.delete_env(:engram, :muse_challenge)
    end)

    Application.put_env(:engram, :muse_challenge, "tok_abc123")
  end

  test "serves exactly the file Muse asks for, uncached, as plain text", %{conn: conn} do
    conn = conn |> put_req_header("accept", "text/plain") |> get(@path <> "tok_abc123")

    assert conn.status == 200
    assert conn.resp_body == "muse-challenge=tok_abc123"
    assert ["text/plain" <> _] = get_resp_header(conn, "content-type")
    refute Enum.any?(get_resp_header(conn, "cache-control"), &(&1 =~ "public"))
  end

  test "404s for a token that is not ours, without echoing it", %{conn: conn} do
    conn = get(conn, @path <> "someone-elses")

    assert conn.status == 404
    assert conn.resp_body == ""
  end

  test "404s when no token is configured", %{conn: conn} do
    Application.delete_env(:engram, :muse_challenge)

    assert get(conn, @path <> "tok_abc123").status == 404
  end
end
