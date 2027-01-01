defmodule Engram.Vector.QdrantReqOptsTest do
  @moduledoc """
  Per-purpose Req options: user-facing search must fail fast (short
  receive_timeout, and one retry only of a connection lost before any response:
  a brownout must not pin `/api/search` requests for 30s x 4 attempts), while indexing keeps the patient defaults
  (Oban retries the whole job anyway, but transient in-call retries save
  attempts).
  """
  use ExUnit.Case, async: true

  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant

  describe "req_opts/1" do
    test "search purpose: short timeout, one retry of a lost connection only" do
      opts = Qdrant.req_opts(:search)

      assert opts[:max_retries] == 1

      for reason <- [:closed, :econnrefused],
          do: assert(opts[:retry].(nil, %Req.TransportError{reason: reason}) == {:delay, 0})

      refute opts[:retry].(nil, %Req.TransportError{reason: :timeout})
      refute opts[:retry].(nil, %Req.Response{status: 503})
      assert opts[:receive_timeout] <= 5_000
      # A stopped host answers no SYN; Req's connect default is 30 s.
      assert opts[:connect_options][:timeout] <= 2_500
    end

    test "indexing purpose: patient timeout, retry follows :qdrant_retry config" do
      ServiceConfig.put_override(:qdrant_retry, :transient)
      opts = Qdrant.req_opts(:indexing)

      assert opts[:retry] == :transient
      assert opts[:max_retries] == 3
      assert opts[:receive_timeout] == 30_000
    end
  end

  describe "search path behavior" do
    setup do
      bypass = Bypass.open()
      ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
      # Force retries ON so a regression (search using the indexing opts)
      # shows up as extra attempts.
      ServiceConfig.put_override(:qdrant_retry, :transient)
      # Pin a generous receive_timeout: under full-suite load the BEAM scheduler
      # can starve the Bypass handler past search's 5s fail-fast, so Req times
      # out before the 503 lands and the attempt counter reads 0 (#886). We're
      # asserting attempt COUNT, not fail-fast latency, so a wide budget is safe.
      ServiceConfig.put_override(:qdrant_search_timeout, 30_000)
      %{bypass: bypass}
    end

    test "search makes exactly one attempt on a 503", %{bypass: bypass} do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Bypass.stub(bypass, "POST", "/collections/c/points/query", fn conn ->
        Agent.update(counter, &(&1 + 1))
        Plug.Conn.send_resp(conn, 503, ~s({"status":"overloaded"}))
      end)

      assert {:error, _} =
               Qdrant.search("c", [0.1, 0.2], user_id: Ecto.UUID.generate(), limit: 1)

      assert Agent.get(counter, & &1) == 1
    end
  end

  # One of two servers stops: its open connections close under the request, and
  # the load balancer gives the next connection to the other one.
  test "a search survives a connection closed under it" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{port}")
    body = ~s({"result":{"points":[]}})

    answer =
      "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
        "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body

    server =
      Task.async(fn ->
        for reply <- [nil, answer] do
          {:ok, socket} = :gen_tcp.accept(listen, 10_000)
          {:ok, _request} = :gen_tcp.recv(socket, 0, 10_000)
          if reply, do: :ok = :gen_tcp.send(socket, reply)
          :gen_tcp.close(socket)
        end
      end)

    assert {:ok, []} = Qdrant.search("c", [0.1, 0.2], user_id: Ecto.UUID.generate(), limit: 1)
    Task.await(server)
  end
end
