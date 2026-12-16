defmodule Engram.KeywordStore.Tantivy.ClientTest do
  use ExUnit.Case, async: true

  alias Engram.KeywordStore.Tantivy.Client

  defp transport(cfg), do: Client.connect_options(cfg)[:transport_opts]

  test "inline cacerts verify the peer and win over a CA file" do
    t = transport(cacerts: ["der"], ca_file: "/etc/kw/ca.pem")
    assert t[:verify] == :verify_peer
    assert t[:cacerts] == ["der"]
    refute Keyword.has_key?(t, :cacertfile)
  end

  test "a CA file verifies the peer against it" do
    t = transport(ca_file: "/etc/kw/ca.pem")
    assert t[:verify] == :verify_peer
    assert t[:cacertfile] == "/etc/kw/ca.pem"
  end

  test "no CA: the default trust store" do
    assert Client.connect_options([]) == [protocols: [:http1], timeout: 1_000]
  end

  # A stopped or blackholed kwsearch host answers no SYN: without a connect
  # timeout Req waits its default 30 s, and a keyword-mode search holds its
  # search-pool slot that long (the hybrid leg is cut at :timeout_ms + 100).
  test "the TCP connect is bounded by :timeout_ms, like the receive" do
    assert Client.connect_options(timeout_ms: 250)[:timeout] == 250
    assert Client.connect_options(ca_file: "/etc/kw/ca.pem")[:timeout] == 1_000
  end

  # The keyword-only leg runs in the request process: a 200 that is not the
  # promised hit list must come back as a bounded error, never raise (a 500).
  describe "search/4, a 200 reply" do
    setup do
      Engram.ServiceConfig.put_override(:kwsearch,
        url: "http://kwsearch.test",
        allow_http: true,
        token_keys: ["test-token-key-0123456789abcdef01234567"]
      )

      :ok
    end

    defp reply(body) do
      Engram.ServiceConfig.put_override(:kwsearch_req_options,
        plug: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(body))
        end
      )

      Client.search(
        "00000000-0000-4000-8000-000000000001",
        ["00000000-0000-4000-8000-000000000002"],
        [1],
        []
      )
    end

    test "well-formed hits parse, integer scores as floats" do
      assert reply(%{"hits" => [["a", 2], ["b", 1.5]]}) ==
               {:ok, [%{qdrant_id: "a", score: 2.0}, %{qdrant_id: "b", score: 1.5}]}
    end

    for {name, body} <- [
          {"a non-numeric score", %{"hits" => [["a", "high"]]}},
          {"a non-string id", %{"hits" => [[7, 1.0]]}},
          {"hits not a list", %{"hits" => "oops"}},
          {"a hit that is not a pair", %{"hits" => [["a"]]}},
          {"no hits key", %{"other" => []}}
        ] do
      test "#{name} is :kwsearch_bad_body" do
        assert reply(unquote(Macro.escape(body))) == {:error, :kwsearch_bad_body}
      end
    end
  end
end
