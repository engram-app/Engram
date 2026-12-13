defmodule EngramWeb.RemoteIp do
  @moduledoc """
  Resolves the real client IP for rate limiting.

  In prod the request path is Cloudflare → AWS ALB → ECS (Bandit), so
  `conn.remote_ip` is the ALB's private IP — identical for every external
  client. Keying a rate limiter on it collapses every per-IP bucket into one
  shared bucket. The fix is to trust Cloudflare's `CF-Connecting-IP` header,
  which Cloudflare *overwrites* with the true client IP on every proxied
  request (unspoofable through Cloudflare — unlike `X-Forwarded-For`, which it
  appends to and a client can pre-seed).

  ## Trust model — AOP coupling (READ BEFORE CHANGING)

  Trusting that header is only safe because prod enforces **Cloudflare
  Authenticated Origin Pulls (AOP) in `verify` mode** (engram-infra
  `main/envs/prod/aop.tf`, `alb.tf`): the ALB rejects any TLS handshake lacking
  a valid Cloudflare-signed client cert, so every request reaching us provably
  transited Cloudflare. The ALB security group is `0.0.0.0/0` — AOP at the TLS
  layer, NOT a network ACL, is what guarantees CF transit.

  If AOP is ever disabled or set to `passthrough`, `CF-Connecting-IP` becomes
  client-spoofable and `:trust_cf_connecting_ip` MUST be turned off, or the
  rate limiter is bypassable. The flag is default-deny (`config/config.exs`)
  and only flipped on in prod via `runtime.exs` + `TRUST_CF_CONNECTING_IP`.
  Dev / test / self-host / staging-fastraid are not behind Cloudflare+AOP and
  keep using the raw socket IP.
  """

  import Bitwise, only: [>>>: 2, &&&: 2]

  @header "cf-connecting-ip"

  @doc """
  Returns the client IP as an `:inet.ip_address` tuple.

  When `:trust_cf_connecting_ip` is enabled and the `CF-Connecting-IP` header
  holds a valid address, that address is returned; otherwise (flag off, header
  missing, or header unparseable) it falls back to `conn.remote_ip` — the
  fail-safe direction (over-limit, never bypass).
  """
  @spec resolve(Plug.Conn.t()) :: :inet.ip_address()
  def resolve(%Plug.Conn{} = conn) do
    if Application.get_env(:engram, :trust_cf_connecting_ip, false) do
      cf_connecting_ip(conn) || conn.remote_ip
    else
      conn.remote_ip
    end
  end

  @doc """
  The caller's address as a rate-limit bucket key: the full IPv4 address, or
  the IPv6 /64 it sits in (`"2001:db8:1:2::/64"`). Any cheap host holds a
  whole /64, so keying on the full IPv6 address would give it 2^64 buckets.
  An IPv4-mapped IPv6 address keys as its IPv4 address. Every per-IP limiter
  goes through this one function.
  """
  @spec rate_limit_key(Plug.Conn.t()) :: String.t()
  def rate_limit_key(%Plug.Conn{} = conn), do: conn |> resolve() |> ip_key()

  defp ip_key({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: ip_key({high >>> 8, high &&& 0xFF, low >>> 8, low &&& 0xFF})

  defp ip_key({a, b, c, d, _, _, _, _}),
    do: "#{:inet.ntoa({a, b, c, d, 0, 0, 0, 0})}/64"

  defp ip_key(ip), do: ip |> :inet.ntoa() |> to_string()

  @doc """
  Whether the request came through the public edge. Cloudflare sets
  `CF-Connecting-IP` on every request it proxies and a client cannot strip
  it, while health checks (the ALB, the container's own curl) and LAN callers
  reach the app directly without it. Prod's ALB accepts only Cloudflare
  (Authenticated Origin Pulls, see the moduledoc), so there no outside caller
  can look internal. Independent of `:trust_cf_connecting_ip`: presence, not
  the value, is what counts.
  """
  @spec via_edge?(Plug.Conn.t()) :: boolean()
  def via_edge?(%Plug.Conn{} = conn), do: Plug.Conn.get_req_header(conn, @header) != []

  defp cf_connecting_ip(conn) do
    case Plug.Conn.get_req_header(conn, @header) do
      [value | _] -> parse_ip(value)
      [] -> nil
    end
  end

  defp parse_ip(value) do
    case value |> String.trim() |> String.to_charlist() |> :inet.parse_address() do
      {:ok, ip} -> ip
      {:error, _} -> nil
    end
  end
end
