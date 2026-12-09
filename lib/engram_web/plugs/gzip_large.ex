defmodule EngramWeb.Plugs.GzipLarge do
  @moduledoc """
  gzips a successful reply over `min_bytes/0` when the request accepts it.

  For the large-ish read replies only (MCP, sync manifest). SaaS runs Bandit with
  `compress: false` (`Engram.RuntimeConfig.http_compression/1`) and
  Cloudflare compresses only the edge-to-client leg, so these left AWS
  uncompressed. Cloudflare asks the origin for `br, gzip` and decompresses
  for a client that accepts neither. Bandit leaves a reply that already has a
  `content-encoding` alone, so self-host does not compress twice.

  BREACH (reading a secret from compressed sizes) needs a secret and
  attacker-chosen text in one reply, plus a way to make the victim send many
  requests. These routes take a bearer token, never a cookie, so another site
  cannot make a browser send them, and no credential is in the bodies.
  Cloudflare already compresses these replies towards clients that ask.
  Do not plug this into auth, token or cookie routes, and revisit it when
  vaults can be shared.
  """
  @behaviour Plug

  import Plug.Conn

  # Under this the saved bytes are not worth the CPU. From 7 days of prod MCP
  # replies and the NIF bench (docs/context/native-nifs.md, "Reply gzip"): at
  # 4 KiB gzip takes 0.08 ms and saves 71%, about 500 times its CPU cost in
  # egress dollars, and the 4-32 KiB band adds under 1.2 GB a week.
  @min_bytes 4 * 1024

  def min_bytes, do: @min_bytes

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts), do: register_before_send(conn, &compress/1)

  defp compress(%Plug.Conn{status: 200, state: :set, resp_body: body} = conn) do
    if IO.iodata_length(body) > @min_bytes and encodable?(conn) do
      conn = put_resp_header(conn, "vary", vary(conn))

      if accepts_gzip?(conn) do
        conn
        |> EngramWeb.EgressMeter.put_body_bytes(IO.iodata_length(body))
        |> Map.put(:resp_body, Engram.Native.gzip(body))
        |> put_resp_header("content-encoding", "gzip")
      else
        conn
      end
    else
      conn
    end
  end

  defp compress(conn), do: conn

  defp encodable?(conn) do
    get_resp_header(conn, "content-encoding") == [] and
      not Enum.any?(get_resp_header(conn, "cache-control"), &(&1 =~ "no-transform"))
  end

  defp vary(conn),
    do: Enum.join(get_resp_header(conn, "vary") ++ ["accept-encoding"], ", ")

  # RFC 9110 12.5.3: a coding named with q=0 is refused, and `*` covers only
  # codings not named.
  defp accepts_gzip?(conn) do
    codings =
      for header <- get_req_header(conn, "accept-encoding"),
          item <- Plug.Conn.Utils.list(header),
          [name | params] = String.split(item, ";"),
          do: {name |> String.trim() |> String.downcase(), not refused?(params)}

    named = for {name, ok?} <- codings, name in ["gzip", "x-gzip"], do: ok?

    case named do
      [] -> {"*", true} in codings
      _ -> Enum.any?(named)
    end
  end

  defp refused?(params),
    do: Enum.any?(params, &Regex.match?(~r/^\s*q\s*=\s*0(\.0*)?\s*$/i, &1))
end
