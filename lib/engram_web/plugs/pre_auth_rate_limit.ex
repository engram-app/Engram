defmodule EngramWeb.Plugs.PreAuthRateLimit do
  @moduledoc """
  Application-layer rate limiter for the authenticated API pipeline
  (`:authed_api` in `EngramWeb.Router`: `/api/notes`, `/api/search`,
  `/api/folders`, `/api/attachments`, `/api/logs`, `/api/sync`, `/api/mcp`,
  ...). Defense-in-depth for the Cloudflare ruleset dropped in
  engram-infra#361: the Free CF tier cannot count response-conditional
  (auth-rejected) requests, so this plug does.

  It is mounted twice, around `EngramWeb.Plugs.Auth`:

    * `phase: :ip` (default), BEFORE Auth. Counts requests that Auth REJECTS
      (401), per client address and endpoint family. Once an address has
      spent its budget, every further request from it is refused here, before
      any token is verified or any API key looked up. Only rejections count,
      so people sharing one NAT or office address never starve each other by
      working normally, while a stream of garbage, unsigned or random
      credentials from one host is cut off.
    * `phase: :verified`, right AFTER Auth. Counts every request per
      VERIFIED user and endpoint family. This is the per-user ceiling for
      JWT and OAuth traffic (API keys also meet `RequireApiRpsBudget`).

  Nothing the client sends is used as a key before it is verified: an
  unverified JWT `sub` or API-key prefix would let a caller mint a fresh
  bucket per request.

  ## Bucket keys

    * `preauth:<family>:ip:<address>` where `<address>` is
      `EngramWeb.RemoteIp.rate_limit_key/1`: the trusted CF-Connecting-IP in
      prod, else the socket IP; IPv6 aggregated to its /64; never
      `x-forwarded-for`.
    * `preauth:<family>:user:<user id>`.

  `<family>` is the first two path segments (`api/notes`, `api/search`), so a
  family's limit cannot starve another and varying the trailing path mints
  no new bucket.

  ## Limits

  600 per 60 s window per bucket by default. `:pre_auth_rate_limit_override`
  replaces it (CI, load tests); it has its own key so relaxing it cannot relax
  another limiter.

  ## Response

  Over the limit: 429 `{"error":"rate_limited"}` with `Retry-After`,
  `X-RateLimit-Limit` and `X-RateLimit-Remaining: 0`. The verified phase also
  puts the limit and remaining count on allowed responses so a well-behaved
  client can self-throttle.
  """

  import Plug.Conn

  alias EngramWeb.Plugs.Halt
  alias EngramWeb.RateLimiter

  @default_limit 600
  @default_period_ms 60_000

  def init(opts) do
    %{
      phase: Keyword.get(opts, :phase, :ip),
      limit: Keyword.get(opts, :limit, @default_limit),
      period: Keyword.get(opts, :period, @default_period_ms)
    }
  end

  def call(%Plug.Conn{} = conn, %{phase: :ip, limit: limit, period: period}) do
    limit = effective_limit(limit)
    key = ip_key(conn)

    if RateLimiter.peek(key, period, limit) == 0 do
      deny(conn, limit, RateLimiter.window_reset_ms(period))
    else
      register_before_send(conn, fn sent ->
        _ = if sent.status == 401, do: RateLimiter.hit(key, period, limit, :preauth)
        sent
      end)
    end
  end

  def call(%Plug.Conn{assigns: %{current_user: %{id: user_id}}} = conn, %{phase: :verified} = o) do
    limit = effective_limit(o.limit)

    case RateLimiter.hit("preauth:#{family(conn)}:user:#{user_id}", o.period, limit, :preauth) do
      {:allow, count} ->
        conn
        |> put_resp_header("x-ratelimit-limit", Integer.to_string(limit))
        |> put_resp_header("x-ratelimit-remaining", Integer.to_string(max(limit - count, 0)))

      {:deny, retry_after_ms} ->
        deny(conn, limit, retry_after_ms)
    end
  end

  # Auth halted, or the pipeline has no user: nothing verified to count.
  def call(conn, %{phase: :verified}), do: conn

  defp deny(conn, limit, retry_after_ms) do
    conn
    |> put_resp_header("x-ratelimit-limit", Integer.to_string(limit))
    |> put_resp_header("x-ratelimit-remaining", "0")
    |> put_resp_header("x-engram-error", "rate_limited")
    |> Halt.rate_limited(retry_after_ms)
  end

  # Test/CI override knob. Mirrors `:rate_limit_override` but with its own
  # app-env key so adjusting one limiter cannot relax the other.
  defp effective_limit(default) do
    Application.get_env(:engram, :pre_auth_rate_limit_override) || default
  end

  defp ip_key(conn),
    do: "preauth:#{family(conn)}:ip:#{EngramWeb.RemoteIp.rate_limit_key(conn)}"

  defp family(conn) do
    conn
    |> EngramWeb.RequestMeta.matched_route()
    |> String.split("/", trim: true)
    |> Enum.take(2)
    |> Enum.join("/")
  end
end
