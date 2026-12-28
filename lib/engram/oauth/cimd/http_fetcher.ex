defmodule Engram.OAuth.Cimd.HttpFetcher do
  @moduledoc """
  Default `Engram.OAuth.Cimd.Fetcher`: applies the SSRF guard, then fetches the
  document with Mint over a connection pinned to the validated address.

  The transport is `Engram.Http.PinnedFetch` (shared with the ChatGPT file
  import): Mint directly, one connection per attempt, no pool. The vendor hostname is
  attacker-chosen (any CIMD `client_id`, wildcard DNS), and TLS must verify
  that NAME on a connection dialed to a pinned IP. Through Req/Finch the
  hostname is a pool option, so every distinct host started a permanent Finch
  instance under a new atom (second review of #1974). A fetch here is rare
  (results are cached and persisted), so a pool buys nothing. See
  `Engram.Http.SsrfGuard` for why the URL is pinned to an address at all.
  """

  @behaviour Engram.OAuth.Cimd.Fetcher

  alias Engram.Http.PinnedFetch
  alias Engram.Http.SsrfGuard
  alias Engram.Logger.Metadata
  alias Engram.OAuth.Cimd.Fetcher

  require Logger

  @max_body_bytes 64 * 1024

  # #1974: one fetch, every address and the retry included, finishes inside
  # 3 s, well under the ~10 s ChatGPT and Claude give the token request. Each
  # connect gets 1.5 s so a black-holed address leaves room for the next one.
  @budget_ms 3_000
  @connect_timeout_ms 1_500

  @user_agent "Engram-OAuth/1.0 (+https://engram.page)"

  @doc "The hard budget for one `fetch_target/1`, every attempt included, in ms."
  @spec budget_ms() :: unquote(@budget_ms)
  def budget_ms, do: @budget_ms

  @typedoc "A validated, address-pinned fetch target."
  @type target :: %{
          required(:url) => String.t(),
          required(:host) => String.t(),
          optional(:ips) => [:inet.ip_address()],
          optional(any) => any
        }

  @typedoc """
  Where a transport failure happened. `:connect` covers TCP and the TLS
  handshake unless the TLS layer said so itself; `:recv` is a response that
  started (or never came) inside the budget.
  """
  @type phase :: PinnedFetch.phase()

  @impl true
  def fetch(url) do
    with {:ok, target} <- SsrfGuard.resolve(url) do
      fetch_target(target)
    end
  end

  @doc """
  Fetches an already-validated target.

  Public so the transport's own behaviour — the body cap, the content-type check,
  a non-200, a redirect it must not follow, failover and the time budget — can
  be tested against a local server. `Engram.Http.SsrfGuard` would never
  *produce* a loopback target, which is exactly why the guard is applied in
  `fetch/1` and not here: one function decides what may be fetched, the other
  fetches what it is handed.

  Tries each address in `target.ips` (or the pinned `url` alone) in order, then
  the first once more, stopping at the first answer that is not a transport
  error, a 5xx or a 429. Every attempt shares one #{@budget_ms} ms deadline.
  """
  @spec fetch_target(target()) :: {:ok, map()} | {:error, term()}
  def fetch_target(target) do
    deadline = now_ms() + @budget_ms
    [first | _] = candidates = attempts(target)
    try_attempts(candidates ++ [first], target.host, deadline, {:error, :budget_exhausted})
  end

  defp attempts(target), do: PinnedFetch.candidates(target)

  defp try_attempts([], _host, _deadline, last), do: last

  defp try_attempts([{url, ip} | rest], host, deadline, last) do
    remaining = deadline - now_ms()

    if remaining <= 0 do
      last
    else
      case attempt(url, ip, host, remaining) do
        {:error, {:transport_error, _, _}} = error ->
          try_attempts(rest, host, deadline, error)

        # A 5xx or 429 is the vendor's transient trouble: try the next attempt.
        {:error, {:http_status, s}} = error when s >= 500 or s == 429 ->
          try_attempts(rest, host, deadline, error)

        result ->
          result
      end
    end
  end

  # The request runs in its own process so the deadline is HARD: a vendor
  # dribbling a byte every few seconds would otherwise hold the token request
  # open indefinitely (`PinnedFetch.bounded/2`). The attempt reports its
  # phase as it goes, so a kill at the deadline still says where it stalled.
  defp attempt(url, ip, host, remaining) do
    started = now_ms()

    result =
      case PinnedFetch.bounded(
             &request(URI.parse(url), ip, host, started + remaining, &1),
             remaining
           ) do
        {:ok, result} ->
          result

        {:exit, phase, reason} ->
          {:error, {:transport_error, phase || :connect, reason_of(reason)}}

        {:timeout, phase} ->
          {:error, {:transport_error, phase || :connect, :timeout}}
      end

    log_failure(result, host, ip, now_ms() - started)
    result
  end

  defp request(uri, ip, host, deadline, phase) do
    phase.(:connect)

    case PinnedFetch.connect(uri, ip, host, min(@connect_timeout_ms, deadline - now_ms())) do
      {:ok, conn} ->
        phase.(:recv)

        try do
          get(conn, uri, host, deadline)
        after
          PinnedFetch.close(conn)
        end

      {:error, _} = error ->
        error
    end
  end

  defp get(conn, uri, host, deadline) do
    headers = [
      {"accept", "application/json, application/jwk-set+json"},
      {"user-agent", @user_agent}
    ]

    with {:ok, conn, ref} <- PinnedFetch.request(conn, "GET", uri, host, headers) do
      PinnedFetch.fold(
        conn,
        ref,
        %{status: nil, headers: nil, body: ""},
        &collect/2,
        deadline,
        :infinity
      )
    end
  end

  # A redirect is a NEW URL, and following it would bypass the guard that
  # approved the first one, so a 3xx is just a status. The body is capped while
  # it streams: checking `byte_size` after the response completes would mean
  # already holding a hostile vendor's whole body in memory.
  # A non-200 is decided by its status line: its body is never the document,
  # so reading (and capping) it would only turn a 503 into body_too_large.
  defp collect({:status, 200}, acc), do: {:cont, %{acc | status: 200}}
  defp collect({:status, status}, _acc), do: {:halt, {:error, {:http_status, status}}}

  # The first headers frame is the response's; a later one is chunked
  # trailers, which must not replace it (the content-type lives here).
  defp collect({:headers, headers}, %{headers: nil} = acc), do: {:cont, %{acc | headers: headers}}
  defp collect({:headers, _trailers}, acc), do: {:cont, acc}

  defp collect({:data, data}, acc) do
    body = acc.body <> data

    if byte_size(body) > @max_body_bytes,
      do: {:halt, {:error, :body_too_large}},
      else: {:cont, %{acc | body: body}}
  end

  defp collect(:done, acc), do: {:halt, finish(acc)}

  defp finish(%{status: 200} = response), do: decode(response)

  # One line per failed attempt, so a failover that ends in success still
  # shows which address stalled. This is the evidence the 2026-10-13 timeout
  # did not leave (#1974).
  defp log_failure({:error, {:transport_error, phase, reason}}, host, ip, duration_ms) do
    Logger.warning(
      "mcp_cimd_fetch_failed",
      Metadata.with_category(:warning, :lifecycle,
        cimd_host: host,
        dialed_ip: ip && to_string(:inet.ntoa(ip)),
        family: family(ip),
        phase: phase,
        reason: inspect(reason),
        duration_ms: duration_ms
      )
    )
  end

  defp log_failure(_result, _host, _ip, _duration_ms), do: :ok

  defp family({_, _, _, _}), do: :inet
  defp family({_, _, _, _, _, _, _, _}), do: :inet6
  defp family(_), do: nil

  defp now_ms, do: PinnedFetch.now_ms()
  defp reason_of(reason), do: PinnedFetch.reason_of(reason)

  defp decode(%{body: body} = response) do
    if json_content_type?(response) do
      case Engram.Json.decode(body) do
        {:ok, document} when is_map(document) -> {:ok, put_max_age(document, response)}
        _ -> {:error, :invalid_json}
      end
    else
      {:error, :not_json}
    end
  end

  defp put_max_age(document, %{headers: headers}) do
    case max_age(headers || %{}) do
      nil -> document
      seconds -> Map.put(document, Fetcher.max_age_key(), seconds)
    end
  end

  @doc false
  # Public for its test: Bypass always sends a `cache-control`, so "absent"
  # cannot be produced end to end. `Expires` is ignored; it is legacy.
  @spec max_age(map() | list()) :: non_neg_integer() | nil
  def max_age(headers) do
    directives =
      headers
      |> Enum.flat_map(fn {name, values} ->
        if String.downcase(name) == "cache-control", do: List.wrap(values), else: []
      end)
      |> Enum.flat_map(&String.split(&1, ","))
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))

    cond do
      Enum.any?(directives, &(&1 in ["no-store", "no-cache"])) -> 0
      seconds = Enum.find_value(directives, &parse_max_age/1) -> seconds
      true -> nil
    end
  end

  defp parse_max_age("max-age=" <> value) do
    case Integer.parse(value) do
      # Capped at a day, the most `Cimd` honours, so it always fits the int4
      # column: a millisecond mix-up (`max-age=31536000000`) must not raise.
      {seconds, ""} when seconds >= 0 -> min(seconds, 24 * 3600)
      _ -> nil
    end
  end

  defp parse_max_age(_), do: nil

  # `application/json` or any `+json` structured suffix (RFC 6839), which is
  # how a JWKS is properly served: `application/jwk-set+json`.
  defp json_content_type?(%{headers: headers}) do
    (headers || [])
    |> Enum.filter(fn {name, _} -> String.downcase(name) == "content-type" end)
    |> Enum.any?(fn {_name, value} ->
      mime = value |> String.split(";") |> hd() |> String.trim() |> String.downcase()
      mime == "application/json" or String.ends_with?(mime, "+json")
    end)
  end
end
