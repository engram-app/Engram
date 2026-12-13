defmodule EngramWeb.Plugs.GzipLargeTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias EngramWeb.Plugs.GzipLarge

  @min GzipLarge.min_bytes()

  test "the cutoff is 4 KiB, set from prod reply sizes and the bench" do
    assert @min == 4_096
  end

  defp reply(accept, body, opts \\ []) do
    conn = conn(:post, "/api/mcp")
    conn = if accept, do: put_req_header(conn, "accept-encoding", accept), else: conn

    conn
    |> GzipLarge.call(GzipLarge.init([]))
    |> merge_resp_headers(Keyword.get(opts, :headers, []))
    |> send_resp(Keyword.get(opts, :status, 200), body)
  end

  defp encoding(conn), do: get_resp_header(conn, "content-encoding")

  test "gzips a reply over the threshold when the client accepts it" do
    body = String.duplicate("a", @min + 1)
    conn = reply("br, gzip", body)

    assert encoding(conn) == ["gzip"]
    assert get_resp_header(conn, "vary") == ["accept-encoding"]
    assert :zlib.gunzip(conn.resp_body) == body
  end

  test "leaves a reply at the threshold alone" do
    body = String.duplicate("a", @min)
    conn = reply("gzip", body)

    assert encoding(conn) == []
    assert conn.resp_body == body
  end

  test "honours Accept-Encoding" do
    body = String.duplicate("a", @min + 1)

    for accept <- [
          nil,
          "",
          "identity",
          "br",
          "gzip;q=0",
          "gzip; q=0.000, br",
          "*;q=0",
          "*, gzip;q=0",
          "xgzipx"
        ] do
      conn = reply(accept, body)
      assert encoding(conn) == [], "gzipped for #{inspect(accept)}"
      assert conn.resp_body == body
      # A shared cache must still key on the header.
      assert get_resp_header(conn, "vary") == ["accept-encoding"]
    end

    for accept <- ["gzip", "GZIP", "deflate, gzip;q=0.5", "*", "x-gzip"] do
      assert encoding(reply(accept, body)) == ["gzip"], "plain for #{inspect(accept)}"
    end
  end

  test "leaves errors, encoded and no-transform replies alone" do
    body = String.duplicate("a", @min + 1)

    assert encoding(reply("gzip", body, status: 403)) == []
    assert encoding(reply("gzip", body, headers: [{"content-encoding", "br"}])) == ["br"]

    conn = reply("gzip", body, headers: [{"cache-control", "private, no-transform"}])
    assert encoding(conn) == []
  end

  test "records the uncompressed size for the egress meter when it compresses" do
    body = String.duplicate("a", @min + 1)
    conn = reply("gzip", body)

    assert conn.private[:engram_resp_body_bytes] == byte_size(body)
  end

  test "records no size when it leaves the reply alone" do
    conn = reply("gzip", "small")

    refute Map.has_key?(conn.private, :engram_resp_body_bytes)
  end
end
