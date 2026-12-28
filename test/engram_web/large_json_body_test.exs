defmodule EngramWeb.LargeJsonBodyTest do
  @moduledoc """
  Large JSON bodies inside the note limit are accepted, and a body refused
  after it was read ends the request at once.

  Prod 2026-12-28: 1.7 MB MCP appends and a 5.8 MB note sync got a 413 from
  Plug's JSON heap cap, and each MCP refusal then held its connection for 30 s
  waiting for body bytes that had already been read.
  """
  use EngramWeb.ConnCase, async: false

  setup :authed_api_conn

  defp json_post(conn, path, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> post(path, body)
  end

  # Python's json.dumps escapes every non-ASCII character.
  defp mcp_call(escaped) do
    ~s({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"no_such_tool",) <>
      ~s("arguments":{"content":"#{escaped}"}}})
  end

  test "a 1.7 MB escaped MCP body is parsed, not refused", %{conn: conn} do
    body = mcp_call(String.duplicate("\\u0436\\u0438 ", 130_000))
    assert json_post(conn, "/api/mcp", body).status == 200
  end

  test "a 9 MB note with escapes parses under the JSON heap cap" do
    line = "Some **text** with a [[Link]] and \"quotes\".\n"
    content = String.duplicate(line, div(9_000_000, byte_size(line)))
    body = Jason.encode!(%{path: "big.md", content: content, mtime: 1.0})

    conn =
      :post
      |> Plug.Test.conn("/x", body)
      |> put_req_header("content-type", "application/json")
      |> Plug.Parsers.call(Plug.Parsers.init(authed_opts()))

    assert conn.body_params["content"] == content
  end

  # Under Plug's heap cap, so not a 413.
  test "many short strings under the value limit are accepted" do
    rows = List.duplicate("abcde", 99_000)
    assert parse(%{"a" => rows}, authed_opts()).body_params["a"] == rows
  end

  test "small maps past the value limit are refused, sooner before login" do
    maps = fn n -> %{"a" => List.duplicate(%{"k" => 1}, n)} end

    assert parse(maps.(6_000), public_opts()).body_params == maps.(6_000)
    assert parse(maps.(30_000), authed_opts()).body_params == maps.(30_000)

    for {n, opts} <- [{40_000, public_opts()}, {7_000, public_opts()}, {40_000, authed_opts()}] do
      assert_raise Plug.Parsers.ParseError, ~r/too many values/, fn -> parse(maps.(n), opts) end
    end
  end

  # This plug parses before the rate limit and the token check.
  test "a spent log budget decodes only small bodies" do
    alias EngramWeb.Plugs.ClientLogsThrottle

    refuse = fn lines ->
      conn =
        :post
        |> Plug.Test.conn("/api/logs", Jason.encode!(%{"logs" => lines}))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer #{Ecto.UUID.generate()}")

      ClientLogsThrottle.mark_spent(conn, Ecto.UUID.generate())
      ClientLogsThrottle.call(conn, [])
    end

    line = %{"k" => 1}
    small = refuse.(List.duplicate(line, 200))
    large = refuse.(List.duplicate(line, 7_000))

    assert {small.status, length(small.body_params["logs"])} == {200, 200}
    assert {large.status, large.body_params} == {200, %Plug.Conn.Unfetched{aspect: :body_params}}
  end

  test "a dense body that needs far more memory than its size is still refused" do
    body = ~s({"a":[) <> String.duplicate("1,", 4_000_000) <> "1]}"

    assert_raise Plug.Parsers.ParseError, ~r/too many values/, fn ->
      :post
      |> Plug.Test.conn("/x", body)
      |> put_req_header("content-type", "application/json")
      |> Plug.Parsers.call(Plug.Parsers.init(authed_opts()))
    end
  end

  defp parse(params, opts) do
    :post
    |> Plug.Test.conn("/x", Jason.encode!(params))
    |> put_req_header("content-type", "application/json")
    |> Plug.Parsers.call(Plug.Parsers.init(opts))
  end

  defp public_opts, do: EngramWeb.BodyLimits.public_parser_opts()
  defp authed_opts, do: Keyword.delete(EngramWeb.BodyLimits.authed_parser_opts(), :after_auth)

  describe "over a real Bandit socket" do
    setup do
      test = self()
      port = EngramWeb.TestBandit.start!()
      id = "large-json-#{inspect(make_ref())}"

      :telemetry.attach(
        id,
        [:bandit, :request, :stop],
        fn _event, _measure, meta, _ -> send(test, {:bandit_stop, meta[:error]}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      on_exit(fn -> :gen_tcp.close(sock) end)
      %{sock: sock}
    end

    # Bigger than one socket read: a tiny body arrives with the headers and is
    # still buffered, which hides the wait.
    @filler String.duplicate("a", 300_000)

    defp send_json(sock, path, key, body) do
      :ok =
        :gen_tcp.send(sock, [
          "POST #{path} HTTP/1.1\r\nhost: localhost\r\nauthorization: Bearer #{key}\r\n",
          "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n",
          body
        ])

      {:ok, data} = :gen_tcp.recv(sock, 0, 5_000)
      data
    end

    test "a refused MCP body ends the request right after the answer",
         %{sock: sock, api_key: key} do
      data = send_json(sock, "/api/mcp", key, ~s({"jsonrpc":"2.0","method":"#{@filler}))

      assert data =~ "HTTP/1.1 400"
      assert data =~ "Parse error"
      assert_receive {:bandit_stop, nil}, 2_000
    end

    test "an unparseable log batch from a throttled client ends the request too",
         %{sock: sock, api_key: key, user: user} do
      build_conn()
      |> put_req_header("authorization", "Bearer #{key}")
      |> EngramWeb.Plugs.ClientLogsThrottle.mark_spent(user.id)

      data = send_json(sock, "/api/logs", key, ~s({"logs":["#{@filler}))

      assert data =~ "HTTP/1.1 200"
      assert data =~ "throttled"
      assert_receive {:bandit_stop, nil}, 2_000
    end
  end
end
