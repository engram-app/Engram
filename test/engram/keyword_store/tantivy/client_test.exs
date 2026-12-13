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
    assert Client.connect_options([]) == [protocols: [:http1]]
  end
end
