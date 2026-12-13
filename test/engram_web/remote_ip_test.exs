defmodule EngramWeb.RemoteIpTest do
  use ExUnit.Case, async: false

  alias EngramWeb.RemoteIp

  # remote_ip is set on a bare Plug.Conn; no HTTP needed.
  defp conn(remote_ip, headers \\ []) do
    %Plug.Conn{remote_ip: remote_ip, req_headers: headers}
  end

  defp with_trust(value, fun) do
    prev = Application.get_env(:engram, :trust_cf_connecting_ip)
    Application.put_env(:engram, :trust_cf_connecting_ip, value)

    try do
      fun.()
    after
      Application.put_env(:engram, :trust_cf_connecting_ip, prev)
    end
  end

  describe "resolve/1 with trust disabled (default-deny)" do
    test "returns the raw socket IP and ignores CF-Connecting-IP" do
      with_trust(false, fn ->
        c = conn({10, 30, 1, 5}, [{"cf-connecting-ip", "203.0.113.7"}])
        assert RemoteIp.resolve(c) == {10, 30, 1, 5}
      end)
    end
  end

  describe "resolve/1 with trust enabled" do
    test "returns the CF-Connecting-IP when it is a valid address" do
      with_trust(true, fn ->
        c = conn({10, 30, 1, 5}, [{"cf-connecting-ip", "203.0.113.7"}])
        assert RemoteIp.resolve(c) == {203, 0, 113, 7}
      end)
    end

    test "parses an IPv6 CF-Connecting-IP" do
      with_trust(true, fn ->
        c = conn({10, 30, 1, 5}, [{"cf-connecting-ip", "2001:db8::1"}])
        assert RemoteIp.resolve(c) == {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}
      end)
    end

    test "falls back to the socket IP when the header is absent" do
      with_trust(true, fn ->
        assert RemoteIp.resolve(conn({10, 30, 1, 5})) == {10, 30, 1, 5}
      end)
    end

    test "falls back to the socket IP when the header is not a valid IP" do
      with_trust(true, fn ->
        c = conn({10, 30, 1, 5}, [{"cf-connecting-ip", "not-an-ip"}])
        assert RemoteIp.resolve(c) == {10, 30, 1, 5}
      end)
    end

    test "ignores a spoofed-looking empty header value" do
      with_trust(true, fn ->
        c = conn({10, 30, 1, 5}, [{"cf-connecting-ip", ""}])
        assert RemoteIp.resolve(c) == {10, 30, 1, 5}
      end)
    end
  end

  # One cheap VPS holds a whole /64, so a per-address IPv6 limit is a
  # per-request limit. Every per-IP limiter keys on rate_limit_key/1.
  describe "rate_limit_key/1" do
    test "IPv4 keys on the full address" do
      assert RemoteIp.rate_limit_key(conn({203, 0, 113, 7})) == "203.0.113.7"

      refute RemoteIp.rate_limit_key(conn({203, 0, 113, 8})) ==
               RemoteIp.rate_limit_key(conn({203, 0, 113, 7}))
    end

    test "two IPv6 addresses in one /64 share a key" do
      a = conn({0x2001, 0xDB8, 1, 2, 0, 0, 0, 1})
      b = conn({0x2001, 0xDB8, 1, 2, 0xDEAD, 0xBEEF, 0x1234, 0x5678})
      assert RemoteIp.rate_limit_key(a) == RemoteIp.rate_limit_key(b)
      assert RemoteIp.rate_limit_key(a) == "2001:db8:1:2::/64"
    end

    test "neighbouring /64s do not share a key" do
      a = conn({0x2001, 0xDB8, 1, 2, 0, 0, 0, 1})
      b = conn({0x2001, 0xDB8, 1, 3, 0, 0, 0, 1})
      refute RemoteIp.rate_limit_key(a) == RemoteIp.rate_limit_key(b)
    end

    test "an IPv4-mapped IPv6 address keys as its IPv4 address" do
      assert RemoteIp.rate_limit_key(conn({0, 0, 0, 0, 0, 0xFFFF, 0xCB00, 0x7107})) ==
               "203.0.113.7"
    end

    test "uses the trusted CF-Connecting-IP, aggregated" do
      with_trust(true, fn ->
        a = conn({10, 30, 1, 5}, [{"cf-connecting-ip", "2001:db8:1:2::1"}])
        b = conn({10, 30, 1, 5}, [{"cf-connecting-ip", "2001:db8:1:2:ffff::9"}])
        assert RemoteIp.rate_limit_key(a) == "2001:db8:1:2::/64"
        assert RemoteIp.rate_limit_key(b) == "2001:db8:1:2::/64"
      end)
    end
  end

  # Cloudflare sets CF-Connecting-IP on every proxied request and a client
  # cannot remove it, so its absence means the request did not come through
  # the public edge (an ALB or container health check, a LAN caller).
  describe "via_edge?/1" do
    test "true when Cloudflare's header is present, whatever the trust flag" do
      for trust <- [true, false] do
        with_trust(trust, fn ->
          assert RemoteIp.via_edge?(conn({10, 0, 0, 1}, [{"cf-connecting-ip", "203.0.113.7"}]))
          assert RemoteIp.via_edge?(conn({10, 0, 0, 1}, [{"cf-connecting-ip", ""}]))
        end)
      end
    end

    test "false without it" do
      refute RemoteIp.via_edge?(conn({127, 0, 0, 1}))
    end
  end
end
