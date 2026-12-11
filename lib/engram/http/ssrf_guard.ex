defmodule Engram.Http.SsrfGuard do
  @moduledoc """
  Validates an attacker-supplied URL before the server fetches it, and pins the
  fetch to a resolved public address.

  ## Why this exists

  CIMD (`Engram.OAuth.Cimd`) takes a `client_id` URL from an **unauthenticated**
  `/oauth/authorize` request and makes this server fetch it. That is a textbook
  SSRF primitive: without a guard, `client_id=https://169.254.169.254/latest/meta-data/`
  turns our authorization endpoint into a proxy for the instance metadata
  service, and `https://10.0.0.5:6432/` into an internal port scanner.

  ## What it enforces

    * **https only.** No `http`, no `file`, no custom schemes.
    * **Port 443 only.** Rejecting other ports keeps a public-host fetch from
      being aimed at an arbitrary service. Relax this deliberately if a real
      client ever needs it; nothing in the CIMD draft forbids other ports, we
      just have no reason to allow them yet.
    * **No userinfo.** `https://claude.ai@169.254.169.254/` has host
      `169.254.169.254`; a reader sees `claude.ai`. The ambiguity is the bug.
    * **No fragment.** It is never sent to the server, so two `client_id`s
      differing only by fragment would fetch one document as two identities.
    * **Public addresses only.** Every resolved address is checked against the
      reserved IPv4/IPv6 ranges below. If *any* address for the name is
      non-public the whole name is refused, which also covers a split-horizon
      resolver returning one public and one internal answer.
    * **Pinning.** `resolve/1` returns a URL with the host replaced by the
      address it validated. The caller connects to *that*, passing the original
      hostname for SNI and certificate verification (see `Engram.OAuth.Cimd`).
      Handing the *hostname* to the HTTP client instead would re-resolve it, and
      the second answer is free to be `127.0.0.1` — DNS rebinding, where the
      check and the connection disagree.

  ## What it does NOT do

  Redirect following and response-size limits belong to the fetch, not here: a
  redirect is a *new* URL that must come back through `resolve/1`, and a body
  cap needs the streaming response. `Engram.OAuth.Cimd` disables redirects
  outright and caps the body. Rate limiting is also the caller's job.
  """

  import Bitwise

  @max_url_bytes 2048

  @type target :: %{
          url: String.t(),
          host: String.t(),
          ip: :inet.ip_address(),
          ips: [:inet.ip_address(), ...]
        }

  # One deadline for the whole lookup (both families run concurrently). A
  # resolver that stalls must not eat the fetch budget: the 2026-10-13 ChatGPT
  # timeout spent its full 5 s somewhere we could not see (#1974).
  @dns_timeout_ms 1_000

  @doc "The DNS deadline `resolve/2` enforces, in ms."
  @spec dns_timeout_ms() :: unquote(@dns_timeout_ms)
  def dns_timeout_ms, do: @dns_timeout_ms
  # Split by what it takes to decide them: the shape rules need only the URL,
  # the resolution rules need a lookup. `validate_url/1` can only ever return
  # the first set, so promising it might return `:dns_failure` is a lie —
  # dialyzer reports it as `contract_supertype`, and it is right.
  @type shape_reason ::
          :invalid_url
          | :url_too_long
          | :not_https
          | :missing_host
          | :userinfo_present
          | :fragment_present
          | :unsupported_port

  # `:dns_failure` is every lookup that produced no address, and is always
  # transient: OTP's :inet.getaddrs reports `:nxdomain` for SERVFAIL, REFUSED,
  # an unreachable resolver and timeouts too, so a missing name cannot be told
  # apart from a broken resolver (third review of #1974).
  @type reason :: shape_reason() | :dns_failure | :private_address

  # Reserved IPv4 ranges (IANA special-purpose registry). 240.0.0.0/4 covers
  # 255.255.255.255, so broadcast needs no separate entry.
  @v4_blocked [
    # "this network"
    {{0, 0, 0, 0}, 8},
    # private
    {{10, 0, 0, 0}, 8},
    # CGNAT
    {{100, 64, 0, 0}, 10},
    # loopback
    {{127, 0, 0, 0}, 8},
    # link-local, incl. 169.254.169.254 cloud metadata
    {{169, 254, 0, 0}, 16},
    # private
    {{172, 16, 0, 0}, 12},
    # IETF protocol assignments
    {{192, 0, 0, 0}, 24},
    # TEST-NET-1
    {{192, 0, 2, 0}, 24},
    # 6to4 relay anycast
    {{192, 88, 99, 0}, 24},
    # private
    {{192, 168, 0, 0}, 16},
    # benchmarking
    {{198, 18, 0, 0}, 15},
    # TEST-NET-2
    {{198, 51, 100, 0}, 24},
    # TEST-NET-3
    {{203, 0, 113, 0}, 24},
    # multicast
    {{224, 0, 0, 0}, 4},
    # reserved + broadcast
    {{240, 0, 0, 0}, 4}
  ]

  # Reserved IPv6 ranges. 2002::/16 (6to4) and 2001::/32 (Teredo) are included
  # because both embed an IPv4 address a relay will forward to, so a
  # public-looking v6 address can still land on an internal v4 host.
  @v6_blocked [
    # unspecified
    {{0, 0, 0, 0, 0, 0, 0, 0}, 128},
    # loopback
    {{0, 0, 0, 0, 0, 0, 0, 1}, 128},
    # IPv4-compatible (deprecated, ::a.b.c.d): some stacks still route these
    # to the embedded IPv4 address. Covers :: and ::1 too.
    {{0, 0, 0, 0, 0, 0, 0, 0}, 96},
    # IPv4-translated (SIIT, ::ffff:0:a.b.c.d)
    {{0, 0, 0, 0, 0xFFFF, 0, 0, 0}, 96},
    # NAT64
    {{0x64, 0xFF9B, 0, 0, 0, 0, 0, 0}, 96},
    # local-use NAT64 (RFC 8215)
    {{0x64, 0xFF9B, 1, 0, 0, 0, 0, 0}, 48},
    # ORCHID and ORCHIDv2: not routable
    {{0x2001, 0x10, 0, 0, 0, 0, 0, 0}, 28},
    {{0x2001, 0x20, 0, 0, 0, 0, 0, 0}, 28},
    # documentation (RFC 9637)
    {{0x3FFF, 0, 0, 0, 0, 0, 0, 0}, 20},
    # SRv6 SIDs (RFC 9602)
    {{0x5F00, 0, 0, 0, 0, 0, 0, 0}, 16},
    # discard-only
    {{0x100, 0, 0, 0, 0, 0, 0, 0}, 64},
    # Teredo
    {{0x2001, 0, 0, 0, 0, 0, 0, 0}, 32},
    # documentation
    {{0x2001, 0xDB8, 0, 0, 0, 0, 0, 0}, 32},
    # 6to4
    {{0x2002, 0, 0, 0, 0, 0, 0, 0}, 16},
    # unique local
    {{0xFC00, 0, 0, 0, 0, 0, 0, 0}, 7},
    # link-local
    {{0xFE80, 0, 0, 0, 0, 0, 0, 0}, 10},
    # multicast
    {{0xFF00, 0, 0, 0, 0, 0, 0, 0}, 8}
  ]

  @doc """
  Validates `url` and resolves it to a single public address.

  Returns `{:ok, %{url: pinned, host: original_host, ip: address, ips: all}}`
  where `pinned` has the host replaced by the address literal. Connect to
  `pinned` and pass `host` as the TLS hostname, or certificate verification will
  fail against an IP.

  `ips` is every validated address to try in order, for failover: the IPv4
  answers, or the IPv6 ones only when there is no IPv4 answer (our VPC has no
  IPv6 egress). Every answer of BOTH families must still be public, so a
  failover can never reach an address the guard did not approve. `ip`/`url` are
  the first candidate.

  `opts[:getaddrs]` replaces `:inet.getaddrs/3` (tests only) and returns what it
  does: `{:ok, addresses}` or `{:error, reason}`. The lookup is
  bounded by a 1 s deadline either way.
  """
  @spec resolve(term(), keyword()) :: {:ok, target()} | {:error, reason()}
  def resolve(url, opts \\ [])

  def resolve(url, opts) when is_binary(url) do
    with :ok <- check_length(url),
         {:ok, uri} <- parse(url),
         {:ok, [ip | _] = ips} <- pin_addresses(uri.host, opts) do
      {:ok, %{url: pinned_url(uri, ip), host: uri.host, ip: ip, ips: ips}}
    end
  end

  def resolve(_, _opts), do: {:error, :invalid_url}

  @doc "Rewrites `url`'s host to the address literal `ip` (the pinned form)."
  @spec pin_url(String.t(), :inet.ip_address()) :: String.t()
  def pin_url(url, ip), do: url |> URI.parse() |> pinned_url(ip)

  @doc """
  Applies every rule `resolve/1` does **except** DNS resolution.

  For a caller holding an attacker-supplied URL it will not fetch until later:
  it can refuse the shapes that could never be fetched at the point the URL is
  declared, rather than discovering them on every subsequent fetch. `Cimd` uses
  this on a document's `jwks_uri`, which is named at authorize but not read
  until a token exchange.

  DNS is deliberately excluded. A name that fails to resolve right now may be
  fine minutes later, so folding resolution in here would let a transient
  resolver failure be recorded as a permanent verdict on a vendor's document.
  Address filtering still happens at fetch time, where `resolve/1` runs.
  """
  @spec validate_url(term()) :: :ok | {:error, shape_reason()}
  def validate_url(url) when is_binary(url) do
    with :ok <- check_length(url),
         {:ok, _uri} <- parse(url) do
      :ok
    end
  end

  def validate_url(_), do: {:error, :invalid_url}

  defp check_length(url) when byte_size(url) > @max_url_bytes, do: {:error, :url_too_long}
  defp check_length(_), do: :ok

  defp parse(url) do
    case URI.new(url) do
      {:ok, uri} -> validate_uri(uri)
      {:error, _} -> {:error, :invalid_url}
    end
  end

  defp validate_uri(%URI{scheme: scheme}) when scheme != "https", do: {:error, :not_https}

  defp validate_uri(%URI{host: host}) when not is_binary(host) or host == "",
    do: {:error, :missing_host}

  # `is_binary` rather than `not is_nil`: URI leaves both fields nil when absent
  # and a string when present, so the positive form says the same thing and keeps
  # credo's negated-guard check happy.
  defp validate_uri(%URI{userinfo: info}) when is_binary(info), do: {:error, :userinfo_present}
  defp validate_uri(%URI{fragment: frag}) when is_binary(frag), do: {:error, :fragment_present}
  defp validate_uri(%URI{port: port}) when port != 443, do: {:error, :unsupported_port}
  defp validate_uri(%URI{} = uri), do: {:ok, uri}

  # An IP literal skips DNS entirely; a name is resolved and every answer
  # checked. Both end at the same address filter.
  defp pin_addresses(host, opts) do
    charlist = String.to_charlist(host)

    case :inet.parse_address(charlist) do
      {:ok, ip} -> if public_address?(ip), do: {:ok, [ip]}, else: {:error, :private_address}
      {:error, :einval} -> resolve_hostname(charlist, Keyword.get(opts, :getaddrs, &getaddrs/2))
    end
  end

  defp resolve_hostname(charlist, getaddrs) do
    answers = lookup_both(charlist, getaddrs)
    v4 = addresses(answers.inet)
    v6 = addresses(answers.inet6)

    case v4 ++ v6 do
      [] ->
        {:error, :dns_failure}

      addresses ->
        # Reject if ANY answer is non-public, not merely the one we would pin.
        # A resolver that returns both a public and an internal address for a
        # name is either split-horizon or hostile, and we cannot tell which.
        cond do
          not Enum.all?(addresses, &public_address?/1) -> {:error, :private_address}
          v4 != [] -> {:ok, v4}
          true -> {:ok, v6}
        end
    end
  end

  # Both families at once, under one deadline. A family that misses the
  # deadline counts as `{:error, :timeout}`; no address at all is a `:dns_failure`.
  defp lookup_both(charlist, getaddrs) do
    tasks =
      Enum.map([:inet, :inet6], fn family -> Task.async(fn -> getaddrs.(charlist, family) end) end)

    [v4, v6] =
      tasks
      |> Task.yield_many(@dns_timeout_ms)
      |> Enum.map(fn {task, result} ->
        case result || Task.shutdown(task, :brutal_kill) do
          {:ok, {:ok, addresses}} when is_list(addresses) -> {:ok, addresses}
          {:ok, {:error, reason}} -> {:error, reason}
          _ -> {:error, :timeout}
        end
      end)

    %{inet: v4, inet6: v6}
  end

  defp addresses({:ok, addresses}), do: addresses
  defp addresses({:error, _reason}), do: []

  defp getaddrs(charlist, family), do: :inet.getaddrs(charlist, family, @dns_timeout_ms)

  # `URI.to_string/1` brackets a host containing ":" itself, so the literal goes
  # in bare. Adding brackets here yields `https://[[::1]]/`.
  defp pinned_url(uri, ip) do
    URI.to_string(%{uri | host: ip |> :inet.ntoa() |> to_string()})
  end

  @doc """
  True when `address` is a routable public address.

  IPv4-mapped IPv6 (`::ffff:a.b.c.d`) is unwrapped and judged as the IPv4
  address it carries: `::ffff:169.254.169.254` is the metadata service wearing a
  v6 costume.
  """
  @spec public_address?(term()) :: boolean()
  def public_address?({_, _, _, _} = ip), do: not blocked?(ip, @v4_blocked, 8)

  def public_address?({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: public_address?({high >>> 8, high &&& 0xFF, low >>> 8, low &&& 0xFF})

  def public_address?({_, _, _, _, _, _, _, _} = ip), do: not blocked?(ip, @v6_blocked, 16)
  def public_address?(_), do: false

  defp blocked?(ip, ranges, word_bits) do
    value = to_integer(ip, word_bits)
    total_bits = tuple_size(ip) * word_bits

    Enum.any?(ranges, fn {network, prefix_bits} ->
      shift = total_bits - prefix_bits
      value >>> shift == to_integer(network, word_bits) >>> shift
    end)
  end

  defp to_integer(tuple, word_bits) do
    Enum.reduce(Tuple.to_list(tuple), 0, fn part, acc -> (acc <<< word_bits) + part end)
  end
end
