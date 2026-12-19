defmodule Engram.Http.PinnedFetch do
  @moduledoc """
  The pinned Mint transport every server-side fetch of an attacker-chosen
  URL shares (extracted from `Engram.OAuth.Cimd.HttpFetcher`, spec
  `docs/superpowers/specs/2026-12-18-mcp-any-client-upload.md` section 7.3).

  It fetches what it is handed: deciding WHAT may be fetched is
  `Engram.Http.SsrfGuard`'s job (https, port 443, public addresses only),
  and the caller's allowlist on top. This module only makes sure the
  connection goes where the guard said:

    * **Pinned.** The TCP connection is dialed to the address the guard
      validated; the hostname is used only for SNI, certificate checks and
      the `host` header. Nothing here resolves a name, so a DNS answer that
      changes between the check and the connect (rebinding) is never seen.
    * **One connection per attempt, no pool.** The hostname is attacker
      chosen, and a pool keyed on it would grow without bound (second review
      of #1974).
    * **Hard deadline.** `bounded/2` runs the whole attempt in its own
      process and kills it at the budget, so a host dribbling one byte per
      idle window cannot hold the caller past it.
    * **Streaming.** `fold/6` hands the caller each response frame as it
      arrives (passive mode, so TCP backpressure holds the sender while the
      caller works); a body cap is the caller's, counted on the bytes it
      receives.

  Never logs or returns the URL: errors carry a phase and a reason atom.
  """

  @typedoc """
  Where a transport failure happened. `:connect` covers TCP and the TLS
  handshake unless the TLS layer said so itself; `:recv` is a response that
  started (or never came) inside the budget.
  """
  @type phase :: :connect | :tls | :recv

  @type transport_error :: {:transport_error, phase(), atom()}

  @typedoc "One response frame `fold/6` hands its callback."
  @type frame :: {:status, non_neg_integer()} | {:headers, list()} | {:data, binary()} | :done

  @doc """
  Every `{pinned_url, ip}` to try for an `SsrfGuard` target, in order: one per
  validated address (`ips`), or the pinned `url` alone.
  """
  @spec candidates(map()) :: [{String.t(), :inet.ip_address() | nil}]
  def candidates(%{ips: [_ | _] = ips, url: url}),
    do: Enum.map(ips, &{Engram.Http.SsrfGuard.pin_url(url, &1), &1})

  def candidates(%{url: url}) do
    ip =
      case :inet.parse_address(String.to_charlist(URI.parse(url).host || "")) do
        {:ok, ip} -> ip
        _ -> nil
      end

    [{url, ip}]
  end

  @doc """
  Connects to `ip` (or the URI's host when nil, a literal in a pinned URL)
  with `host` as the TLS name and SNI, within `timeout_ms`.
  """
  @spec connect(URI.t(), :inet.ip_address() | nil, String.t(), pos_integer()) ::
          {:ok, Mint.HTTP1.t()} | {:error, transport_error()}
  def connect(%URI{} = uri, ip, host, timeout_ms) do
    case Mint.HTTP1.connect(scheme(uri), ip || uri.host, uri.port,
           mode: :passive,
           # `hostname:` is what makes TLS verify the NAME (and send it as SNI)
           # rather than the address we dialed. Without it the handshake fails
           # against every real host.
           hostname: host,
           transport_opts: [timeout: max(timeout_ms, 1)]
         ) do
      {:ok, conn} -> {:ok, conn}
      # The TLS handshake is part of connect: any failure here is the connect
      # (or the TLS layer, when it says so), never a read.
      {:error, error} -> {:error, {:transport_error, connect_phase(error), reason_of(error)}}
    end
  end

  @doc "Sends a body-less request for `uri`'s path and query, `host` as the host header."
  @spec request(Mint.HTTP1.t(), String.t(), URI.t(), String.t(), [{String.t(), String.t()}]) ::
          {:ok, Mint.HTTP1.t(), reference()} | {:error, transport_error()}
  def request(conn, method, %URI{} = uri, host, headers) do
    target = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

    case Mint.HTTP1.request(conn, method, target, [{"host", host} | headers], nil) do
      {:ok, conn, ref} -> {:ok, conn, ref}
      {:error, _conn, error} -> {:error, {:transport_error, :recv, reason_of(error)}}
    end
  end

  @doc """
  Reads the response to `ref`, handing each frame to `fun.(frame, acc)`,
  which answers `{:cont, acc}` or `{:halt, result}`. Returns the halted
  result, or `{:error, {:transport_error, :recv, reason}}`.

  Each read waits at most `idle_ms` (`:infinity` for none) and never past
  `deadline` (a `System.monotonic_time(:millisecond)` value): a read that
  times out is `:timeout`. A callback that never halts on `:done` gets
  `{:error, {:transport_error, :recv, :closed}}` once the peer closes.
  """
  @spec fold(
          Mint.HTTP1.t(),
          reference(),
          acc,
          (frame(), acc -> {:cont, acc} | {:halt, r}),
          integer(),
          timeout()
        ) :: r | {:error, transport_error()}
        when acc: term(), r: term()
  def fold(conn, ref, acc, fun, deadline, idle_ms) do
    wait = max(min(deadline - now_ms(), idle(idle_ms)), 1)

    case Mint.HTTP1.recv(conn, 0, wait) do
      {:ok, conn, responses} ->
        case Enum.reduce_while(responses, {:cont, acc}, &step(&1, &2, ref, fun)) do
          {:cont, acc} -> fold(conn, ref, acc, fun, deadline, idle_ms)
          {:halt, result} -> result
        end

      # The frames that arrived before the error still reach the callback
      # first, so it can decide on them (a declared length over a cap is
      # that refusal, not a transport error, even when the same packet then
      # broke the parser with bytes past the declared length).
      {:error, _conn, error, responses} ->
        case Enum.reduce_while(responses, {:cont, acc}, &step(&1, &2, ref, fun)) do
          {:halt, result} -> result
          {:cont, _acc} -> {:error, {:transport_error, :recv, reason_of(error)}}
        end
    end
  end

  defp idle(:infinity), do: :infinity
  defp idle(ms) when is_integer(ms), do: ms

  defp step({:status, ref, status}, {:cont, acc}, ref, fun),
    do: wrap(fun.({:status, status}, acc))

  defp step({:headers, ref, headers}, {:cont, acc}, ref, fun),
    do: wrap(fun.({:headers, headers}, acc))

  defp step({:data, ref, data}, {:cont, acc}, ref, fun), do: wrap(fun.({:data, data}, acc))
  defp step({:done, ref}, {:cont, acc}, ref, fun), do: wrap(fun.(:done, acc))
  defp step(_other, state, _ref, _fun), do: {:cont, state}

  defp wrap({:cont, _acc} = cont), do: {:cont, cont}
  defp wrap({:halt, _result} = halt), do: {:halt, halt}

  @doc """
  Runs `fun.(phase)` in its own process under a HARD budget of `budget_ms`:
  past it the process is killed. `phase` is a callback the attempt calls as
  it moves (`:connect`, `:recv`, ...), so a kill still says where it stalled.

  `{:ok, result}`, `{:timeout, last_phase}` or `{:exit, last_phase, reason}`
  (a crash inside the transport fails the attempt, never the caller).
  `last_phase` is nil when the attempt never reported one.
  """
  @spec bounded(((term() -> :ok) -> r), pos_integer()) ::
          {:ok, r} | {:timeout, term()} | {:exit, term(), term()}
        when r: term()
  def bounded(fun, budget_ms) do
    parent = self()
    ref = make_ref()

    phase = fn p ->
      send(parent, {ref, p})
      :ok
    end

    # `async_nolink`: a crash inside the transport must fail this attempt,
    # not the caller waiting on it. Unlinked, the attempt would outlive a
    # caller that dies (an Oban job killed at its timeout or cancelled) and
    # keep pulling for the rest of its budget, so it is tied to the caller.
    task =
      Task.Supervisor.async_nolink(Engram.TaskSupervisor, fn ->
        :ok = die_with(parent)
        fun.(phase)
      end)

    result =
      case Task.yield(task, max(budget_ms, 1)) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> {:ok, result}
        {:exit, reason} -> {:exit, last_phase(ref, nil), reason}
        nil -> {:timeout, last_phase(ref, nil)}
      end

    _ = last_phase(ref, nil)
    result
  end

  # Kills the calling process (the attempt) when `owner` dies, and goes away
  # with the attempt otherwise. A link would also carry an attempt crash to
  # the owner, which `bounded/2` must turn into `{:exit, ...}` instead.
  defp die_with(owner) do
    attempt = self()

    _ =
      spawn(fn ->
        owner_ref = Process.monitor(owner)
        attempt_ref = Process.monitor(attempt)

        receive do
          {:DOWN, ^owner_ref, :process, _, _} -> Process.exit(attempt, :kill)
          {:DOWN, ^attempt_ref, :process, _, _} -> :ok
        end
      end)

    :ok
  end

  # Drains the attempt's phase messages and returns the latest, or `default`.
  defp last_phase(ref, default) do
    receive do
      {^ref, phase} -> last_phase(ref, phase)
    after
      0 -> default
    end
  end

  @doc "The connect failure's phase: `:tls` when the TLS layer said so."
  @spec connect_phase(term()) :: :connect | :tls
  def connect_phase(%{reason: {:tls_alert, _}}), do: :tls
  def connect_phase(_error), do: :connect

  @doc """
  Only the exception's REASON, an atom or a small tagged tuple's tag from the
  transport. Never `Exception.message/1`: it may echo the URL.
  """
  @spec reason_of(term()) :: atom()
  def reason_of(%{reason: reason}) when is_atom(reason), do: reason
  def reason_of(%{reason: {tag, _}}) when is_atom(tag), do: tag
  def reason_of(reason) when is_atom(reason), do: reason
  def reason_of(_other), do: :unknown

  @doc "Closes a connection, ignoring its state."
  @spec close(Mint.HTTP1.t()) :: :ok
  def close(conn) do
    _ = Mint.HTTP1.close(conn)
    :ok
  end

  @doc "A header's values, case-insensitively."
  @spec header(list() | nil, String.t()) :: [String.t()]
  def header(headers, name) do
    for {k, v} <- headers || [], String.downcase(k) == name, do: v
  end

  @doc "Monotonic milliseconds, the clock every deadline here uses."
  @spec now_ms() :: integer()
  def now_ms, do: System.monotonic_time(:millisecond)

  defp scheme(%URI{scheme: "http"}), do: :http
  defp scheme(_uri), do: :https
end
