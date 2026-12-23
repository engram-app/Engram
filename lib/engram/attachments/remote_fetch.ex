defmodule Engram.Attachments.RemoteFetch do
  @moduledoc """
  Pulls one file from a URL a chat host handed us (the ChatGPT
  `openai/fileParams` import, spec
  `docs/superpowers/specs/2026-12-18-mcp-any-client-upload.md` sections 7.3
  and 8.1 to 8.2). The URL comes from a tool call, so a prompt injection may
  have chosen it: every rule here is a security control.

    * **Guard.** `Engram.Http.SsrfGuard`: https only, port 443 only, no
      userinfo or fragment, every resolved address public (a split answer
      refuses the name).
    * **Host rule.** On top, the URL can only reach OpenAI's file servers: a
      subdomain of `oaiusercontent.com`, an Azure Blob account Azure says is
      in OpenAI's tenant (`Engram.Attachments.BlobOwner`, asked at fetch
      time), or one of `allowed_hosts/0` (`OPENAI_FILE_HOSTS`, exact names).
      Any other host is refused before any DNS lookup.
    * **Pinned.** The connection dials the address the guard approved
      (`Engram.Http.PinnedFetch`); the name is used only for SNI, the
      certificate and the host header, so a rebinding answer is never seen.
    * **Redirects.** At most #{2}, each `Location` back through the guard and
      the host rule; anything else is `:redirect_refused`, never followed.
    * **Deadline.** One absolute budget from the request start, the whole
      transfer included (`deadline_ms/1`), plus a #{div(60_000, 1000)} s idle
      read timeout and a #{div(10_000, 1000)} s connect budget.
    * **Size.** The cap is enforced on bytes actually received, so a lying
      or missing `Content-Length` cannot pass it; a declared length over the
      cap refuses before the body is read.
    * **Encoding.** The request asks for `identity` and any other
      `Content-Encoding` is refused: Mint does not decode, so a gzip body
      would be stored as the file, and decoding would open a decompression
      bomb past the cap.

  The URL is never logged, put in telemetry or returned in an error. A host
  the rule refuses is counted and logged by `report_refused_hosts/2`, as a
  label only (`host_label/1`), so a change on OpenAI's side shows up.
  """

  alias Engram.Attachments.BlobOwner
  alias Engram.Http.PinnedFetch
  alias Engram.Http.SsrfGuard
  alias Engram.Logger.Metadata

  require Logger

  @max_redirects 2
  @connect_ms 10_000
  @idle_ms 60_000
  # The per-file deadline: 30 s plus the cap at 1 MB/s, clamped so one file
  # AND its store (S3 complete, ListParts, the DB writes) fit a job run
  # (`Engram.Jobs.longest_timeout/0`, 55 min): the clamp leaves this much.
  @base_ms 30_000
  @bytes_per_s 1_000_000
  @store_margin_ms :timer.minutes(5)
  @user_agent "Engram-Import/1.0 (+https://engram.page)"

  @typedoc "What `stream/4` hands the consumer."
  @type event ::
          {:headers, %{content_length: non_neg_integer() | nil, filename: String.t() | nil}}
          | {:data, binary()}
          | {:done, non_neg_integer()}

  @type refusal ::
          :host_not_allowed
          | BlobOwner.refusal()
          | :redirect_refused
          | :too_large
          | :truncated
          | :encoding_refused
          | :timeout
          | :transport_error
          | {:http_status, non_neg_integer()}
          | SsrfGuard.reason()

  @doc "Most redirects one fetch follows."
  def max_redirects, do: @max_redirects

  @doc """
  Extra exact hosts a pulled URL may name (`OPENAI_FILE_HOSTS`), lowercased.
  They skip the owner check.
  """
  @spec allowed_hosts() :: [String.t()]
  def allowed_hosts do
    :engram
    |> Application.get_env(:openai_file_hosts, [])
    |> List.wrap()
    |> Enum.map(&(&1 |> to_string() |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  The longest pull, in ms: the import job's timeout less
  #{div(@store_margin_ms, 60_000)} min to store what it pulled. Also the
  job's per-run budget for starting files (`RemoteImport.run/2`).
  """
  # No `@spec`: the body is a constant, so pos_integer() is a dialyzer
  # `contract_supertype` (as `Engram.Jobs.longest_timeout/0`).
  def max_deadline_ms, do: Engram.Jobs.longest_timeout() - @store_margin_ms

  @doc """
  The absolute budget for pulling a file of at most `cap` bytes, in ms:
  #{div(@base_ms, 1000)} s plus `cap` at 1 MB/s, at most `max_deadline_ms/0`.
  """
  @spec deadline_ms(non_neg_integer()) :: pos_integer()
  def deadline_ms(cap) when is_integer(cap) and cap >= 0,
    do: min(@base_ms + div(cap * 1000, @bytes_per_s), max_deadline_ms())

  @doc """
  The request-time check of a URL (no DNS): `SsrfGuard.validate_url/1` and
  the shape half of the host rule. `:ok` or `{:error, reason}`. A blob
  account passes here; who owns it is `resolve/2`'s question.
  """
  @spec validate(term()) :: :ok | {:error, refusal()}
  def validate(url) do
    with :ok <- SsrfGuard.validate_url(url), {:ok, _kind} <- host_rule(host(url)), do: :ok
  end

  @doc """
  The fetch-time check: the host rule (its shape before any lookup, then a
  blob account's owner), then `SsrfGuard.resolve/2` (public addresses,
  pinned). A host the rule refuses is reported. `opts`: `by` and `owner`
  (`BlobOwner.check/2` options, the latter for tests), `getaddrs` (the
  guard's test resolver).
  """
  @spec resolve(term(), keyword()) :: {:ok, SsrfGuard.target()} | {:error, refusal()}
  def resolve(url, opts \\ []) do
    with :ok <- SsrfGuard.validate_url(url),
         {:ok, kind} <- host_rule(host(url)),
         :ok <- owner(kind, opts) do
      SsrfGuard.resolve(url, Keyword.take(opts, [:getaddrs]))
    else
      {:error, reason} = refused ->
        _ =
          if reason in [:host_not_allowed, :owner_refused, :owner_unchecked],
            do: report_refused_hosts([host_label(url)], reason)

        refused
    end
  end

  defp owner(:trusted, _opts), do: :ok

  defp owner({:blob, account}, opts),
    do: BlobOwner.check(account, Keyword.take(opts, [:by]) ++ Keyword.get(opts, :owner, []))

  # A real subdomain, at most four labels deep, each a plain DNS label.
  @oai_host ~r/\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.){1,4}oaiusercontent\.com\z/

  # What `host` (lowercase) is by its name alone.
  defp host_rule(host) do
    cond do
      host in allowed_hosts() or host =~ @oai_host -> {:ok, :trusted}
      account = BlobOwner.account(host) -> {:ok, {:blob, account}}
      true -> {:error, :host_not_allowed}
    end
  end

  defp host(url), do: url |> URI.parse() |> Map.get(:host) |> to_string() |> String.downcase()

  @doc """
  The name of `url`'s host as it may be logged: one the host rule accepts by
  its shape, else `"other"` (the caller chose it).
  """
  @spec host_label(String.t()) :: String.t()
  def host_label(url) do
    host = host(url)
    if match?({:ok, _}, host_rule(host)), do: host, else: "other"
  end

  @doc """
  Counts each refused host in `labels` (`host_label/1`; one
  `[:engram, :attachments, :import_host_refused]` event per file, by `reason`
  only) and writes one line naming them. Category `:lifecycle`, so it reaches
  Loki at info.
  """
  @spec report_refused_hosts([String.t()], :host_not_allowed | BlobOwner.refusal()) :: :ok
  def report_refused_hosts([], _reason), do: :ok

  def report_refused_hosts(labels, reason) do
    Enum.each(labels, fn _label ->
      :telemetry.execute(
        [:engram, :attachments, :import_host_refused],
        %{count: 1},
        %{reason: reason}
      )
    end)

    Logger.info(
      "chat_file_host_refused",
      Metadata.with_category(:info, :lifecycle,
        reason: reason,
        file_params_hosts: labels |> Enum.uniq() |> Enum.sort() |> Enum.join(",")
      )
    )
  end

  @doc """
  Streams `url` into `fun.(event, acc)` (`{:cont, acc}` or `{:halt,
  result}`), which runs in the fetch's own process: the consumer may move
  the bytes on (an S3 part upload) as they arrive. The consumer must halt
  on `{:done, bytes}`.

  `opts`: `cap` (bytes, required), `deadline_ms` (default `deadline_ms(cap)`),
  `resolve` (a `(url -> {:ok, target} | {:error, reason})`, default
  `resolve/2`), its `by`, `owner` and `getaddrs`, `idle_ms`.

  `{:ok, result}` with the consumer's halt result, or `{:error, refusal}`.
  A first URL the guard refuses answers the guard's reason; a redirect
  target that fails it answers `:redirect_refused`.
  """
  @spec stream(String.t(), keyword(), acc, (event(), acc -> {:cont, acc} | {:halt, r})) ::
          {:ok, r} | {:error, refusal()}
        when acc: term(), r: term()
  def stream(url, opts, acc, fun) do
    cap = Keyword.fetch!(opts, :cap)
    budget = Keyword.get(opts, :deadline_ms, deadline_ms(cap))
    resolve = Keyword.get(opts, :resolve, &resolve(&1, opts))
    idle = Keyword.get(opts, :idle_ms, @idle_ms)

    case resolve.(url) do
      {:error, _} = refused ->
        refused

      {:ok, target} ->
        deadline = PinnedFetch.now_ms() + budget
        ctx = %{cap: cap, resolve: resolve, idle: idle, deadline: deadline, fun: fun}

        case PinnedFetch.bounded(fn _phase -> hop(url, target, 0, ctx, acc) end, budget) do
          {:ok, result} -> result
          {:timeout, _phase} -> {:error, :timeout}
          {:exit, _phase, _reason} -> {:error, :transport_error}
        end
    end
  end

  defp hop(url, target, hops, ctx, acc) do
    case fetch_once(url, target, ctx, acc) do
      {:redirect, location} -> follow(url, location, hops, ctx, acc)
      other -> other
    end
  end

  # A redirect is a new URL: back through the guard and the host rule, at
  # most `@max_redirects` times. Anything it refuses is `:redirect_refused`.
  defp follow(_url, _location, hops, _ctx, _acc) when hops >= @max_redirects,
    do: {:error, :redirect_refused}

  defp follow(url, location, hops, ctx, acc) do
    next = url |> URI.merge(location) |> URI.to_string()

    case ctx.resolve.(next) do
      {:ok, target} ->
        hop(next, target, hops + 1, ctx, acc)

      # Not a verdict on the target: the pull can be tried again.
      {:error, :owner_unchecked} = unchecked ->
        unchecked

      {:error, _} ->
        {:error, :redirect_refused}
    end
  rescue
    # `URI.merge/2` raises on a Location it cannot parse.
    ArgumentError -> {:error, :redirect_refused}
  end

  # The first validated address only: a pulled file is not latency
  # critical, and one dial keeps the attempt inside its deadline.
  defp fetch_once(_url, target, ctx, acc) do
    [{pinned, ip} | _] = PinnedFetch.candidates(target)
    uri = URI.parse(pinned)
    connect_budget = min(@connect_ms, ctx.deadline - PinnedFetch.now_ms())

    case PinnedFetch.connect(uri, ip, target.host, connect_budget) do
      {:ok, conn} ->
        try do
          request(conn, uri, target.host, ctx, acc)
        after
          PinnedFetch.close(conn)
        end

      {:error, _} ->
        {:error, :transport_error}
    end
  end

  defp request(conn, uri, host, ctx, acc) do
    headers = [
      {"accept-encoding", "identity"},
      {"accept", "*/*"},
      {"user-agent", @user_agent}
    ]

    state = %{status: nil, headers?: false, length: nil, bytes: 0, acc: acc}

    case PinnedFetch.request(conn, "GET", uri, host, headers) do
      {:ok, conn, ref} ->
        case PinnedFetch.fold(conn, ref, state, &frame(&1, &2, ctx), ctx.deadline, ctx.idle) do
          {:error, {:transport_error, _phase, :timeout}} -> timeout_or_idle(ctx)
          {:error, {:transport_error, _phase, _reason}} -> {:error, :transport_error}
          other -> other
        end

      {:error, _} ->
        {:error, :transport_error}
    end
  end

  defp timeout_or_idle(ctx) do
    if PinnedFetch.now_ms() >= ctx.deadline,
      do: {:error, :timeout},
      else: {:error, :transport_error}
  end

  @redirects [301, 302, 303, 307, 308]

  defp frame({:status, status}, state, _ctx) when status == 200 or status in @redirects,
    do: {:cont, %{state | status: status}}

  defp frame({:status, status}, _state, _ctx), do: {:halt, {:error, {:http_status, status}}}

  # A redirect's own headers carry the Location; its body is never read.
  defp frame({:headers, headers}, %{status: s, headers?: false}, _ctx) when s in @redirects do
    case PinnedFetch.header(headers, "location") do
      [location | _] when location != "" -> {:halt, {:redirect, location}}
      _ -> {:halt, {:error, :redirect_refused}}
    end
  end

  defp frame({:headers, headers}, %{headers?: false} = state, ctx) do
    with :ok <- identity(headers),
         {:ok, length} <- content_length(headers),
         :ok <- if(length && length > ctx.cap, do: {:error, :too_large}, else: :ok) do
      meta = %{content_length: length, filename: filename(headers)}
      consume(ctx.fun.({:headers, meta}, state.acc), %{state | headers?: true, length: length})
    else
      {:error, _} = refused -> {:halt, refused}
    end
  end

  # Chunked trailers: never a second set of response headers.
  defp frame({:headers, _trailers}, state, _ctx), do: {:cont, state}

  defp frame({:data, data}, state, ctx) do
    bytes = state.bytes + byte_size(data)

    if bytes > ctx.cap or (state.length != nil and bytes > state.length),
      do: {:halt, {:error, :too_large}},
      else: consume(ctx.fun.({:data, data}, state.acc), %{state | bytes: bytes})
  end

  defp frame(:done, state, ctx) do
    if state.length != nil and state.bytes != state.length do
      {:halt, {:error, :truncated}}
    else
      case ctx.fun.({:done, state.bytes}, state.acc) do
        {:halt, result} -> {:halt, {:ok, result}}
        {:cont, _acc} -> {:halt, {:error, :transport_error}}
      end
    end
  end

  defp consume({:cont, acc}, state), do: {:cont, %{state | acc: acc}}
  defp consume({:halt, result}, _state), do: {:halt, {:ok, result}}

  defp identity(headers) do
    case headers |> PinnedFetch.header("content-encoding") |> Enum.map(&normalize/1) do
      encodings when encodings in [[], [""], ["identity"]] -> :ok
      _ -> {:error, :encoding_refused}
    end
  end

  defp content_length(headers) do
    case PinnedFetch.header(headers, "content-length") do
      [] ->
        {:ok, nil}

      [value | _] ->
        case Integer.parse(String.trim(value)) do
          {n, ""} when n >= 0 -> {:ok, n}
          _ -> {:error, :transport_error}
        end
    end
  end

  # `Content-Disposition: attachment; filename="x.pdf"` (or `filename*=`,
  # RFC 5987). The caller reduces it to a sanitized basename.
  defp filename(headers) do
    with [value | _] <- PinnedFetch.header(headers, "content-disposition"),
         name when is_binary(name) <- extended_filename(value) || plain_filename(value) do
      name
    else
      _ -> nil
    end
  end

  defp extended_filename(value) do
    case Regex.run(~r/filename\*\s*=\s*[^']*'[^']*'([^;]+)/i, value) do
      [_, encoded] -> encoded |> String.trim() |> URI.decode()
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp plain_filename(value) do
    case Regex.run(~r/filename\s*=\s*"([^"]*)"|filename\s*=\s*([^;\s]+)/i, value) do
      [_, quoted] -> quoted
      [_, "", bare] -> bare
      _ -> nil
    end
  end

  defp normalize(value), do: value |> String.trim() |> String.downcase()
end
