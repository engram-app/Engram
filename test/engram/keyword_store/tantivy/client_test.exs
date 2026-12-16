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
end
