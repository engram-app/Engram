defmodule Engram.Attachments.BlobOwner do
  @moduledoc """
  Whether an Azure Blob Storage account belongs to OpenAI, asked of Azure
  itself (spec `docs/superpowers/specs/2026-12-18-mcp-any-client-upload.md`
  section 7.3).

  ChatGPT hands out files on per-region accounts
  (`oaisdmntpr<region>.blob.core.windows.net`). Anyone can register an account
  with such a name, so the name proves nothing. A request with a bearer token
  Azure cannot read answers `401`, and its `WWW-Authenticate` header names the
  Microsoft tenant that owns the account. Only OpenAI's own tenant passes.

  Fails closed: any other answer, a header that is not exactly the expected
  shape, a timeout or a lookup failure is `:owner_unchecked`, never a pass.

    * The request is fixed but for the account name: nothing from the caller's
      path or query is sent, and the token is a dummy, never a credential.
    * It goes through `Engram.Http.SsrfGuard` and the pinned connection,
      follows no redirect, stops at the headers (no body is kept) and has
      5 s in all.
    * A pass is cached per node for an hour, a refusal for a minute, each
      cache up to 1,000 accounts.
    * A user gets 40 uncached checks an hour, so a tool call naming made-up
      accounts cannot turn us into an account scanner.

  Network I/O: call it from a job, never in a request or a transaction.
  """

  alias Engram.Cache
  alias Engram.Http.PinnedFetch
  alias Engram.Http.SsrfGuard
  alias EngramWeb.RateLimiter

  # OpenAI's Microsoft Entra tenant: the issuer in
  # https://login.microsoftonline.com/openai.com/v2.0/.well-known/openid-configuration
  # (measured 2026-12-23). `OPENAI_AZURE_TENANT_ID` overrides it.
  @openai_tenant "a48cca56-e6da-484e-a814-9c849652bcb3"

  # Azure's own rule for an account name; one label, so nothing nests under it.
  @host ~r/\A([a-z0-9]{3,24})\.blob\.core\.windows\.net\z/

  # The header from its first byte through the tenant's URL, then a separator
  # or the end.
  @challenge ~r"\ABearer authorization_uri=https://login\.microsoftonline\.com/([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})/oauth2/authorize(?:[ ,]|\z)"

  # The version is pinned so the shape of the answer does not move.
  @headers [
    {"x-ms-version", "2021-08-06"},
    {"authorization", "Bearer x"},
    {"accept", "*/*"}
  ]

  @budget_ms 5_000
  @max_cached 1_000
  @checks_per_hour 40
  @hour_ms 3_600_000

  @type refusal :: :owner_refused | :owner_unchecked

  @doc "The Microsoft tenant an account must belong to."
  @spec tenant() :: String.t()
  def tenant,
    do: String.downcase(Application.get_env(:engram, :openai_azure_tenant_id) || @openai_tenant)

  @doc "The account `host` (lowercase) names, or nil when it is not a blob host."
  @spec account(String.t()) :: String.t() | nil
  def account(host) do
    case Regex.run(@host, host, capture: :all_but_first) do
      [account] when is_binary(account) -> account
      _ -> nil
    end
  end

  @doc "Most uncached checks one user gets an hour."
  def checks_per_hour, do: @checks_per_hour

  @doc """
  `:ok` when `account` is OpenAI's, `{:error, :owner_refused}` when Azure names
  another owner, `{:error, :owner_unchecked}` when it could not be told.

  `opts`: `by` (the user id the hourly limit counts), and for tests `resolve`
  (as `SsrfGuard.resolve/2`) and `budget_ms`.
  """
  @spec check(String.t(), keyword()) :: :ok | {:error, refusal()}
  def check(account, opts \\ []) do
    with :miss <- cached(:blob_owner, account),
         :miss <- cached(:blob_owner_refused, account) do
      if allowed?(opts[:by]),
        do: account |> ask(opts) |> remember(account),
        # Not cached: the limit is this user's, the answer everyone's.
        else: {:error, :owner_unchecked}
    end
  end

  defp cached(cache, account) do
    case Cache.get(cache, account) do
      {:ok, verdict} -> verdict
      :miss -> :miss
    end
  end

  defp remember(verdict, account) do
    cache = if verdict == :ok, do: :blob_owner, else: :blob_owner_refused
    _ = if Cache.size(cache) < @max_cached, do: Cache.put(cache, account, verdict)
    verdict
  end

  defp allowed?(nil), do: true

  defp allowed?(user_id) do
    match?(
      {:allow, _},
      RateLimiter.hit("blob_owner:#{user_id}", @hour_ms, @checks_per_hour, :blob_owner)
    )
  end

  defp ask(account, opts) do
    resolve = Keyword.get(opts, :resolve, &SsrfGuard.resolve/1)
    budget = Keyword.get(opts, :budget_ms, @budget_ms)
    deadline = PinnedFetch.now_ms() + budget

    with {:ok, target} <- resolve.("https://#{account}.blob.core.windows.net/?comp=list"),
         {:ok, {:ok, headers}} <-
           PinnedFetch.bounded(fn _phase -> challenge(target, deadline) end, budget),
         [value] <- PinnedFetch.header(headers, "www-authenticate"),
         [_, owner] <- Regex.run(@challenge, value) do
      if owner == tenant(), do: :ok, else: {:error, :owner_refused}
    else
      _ -> {:error, :owner_unchecked}
    end
  end

  # The 401's headers, or an error for any other answer.
  defp challenge(target, deadline) do
    [{pinned, ip} | _] = PinnedFetch.candidates(target)
    uri = URI.parse(pinned)
    left = max(deadline - PinnedFetch.now_ms(), 1)

    with {:ok, conn} <- PinnedFetch.connect(uri, ip, target.host, left) do
      try do
        with {:ok, conn, ref} <- PinnedFetch.request(conn, "GET", uri, target.host, @headers) do
          PinnedFetch.fold(conn, ref, nil, &frame/2, deadline, :infinity)
        end
      after
        PinnedFetch.close(conn)
      end
    end
  end

  defp frame({:status, 401}, acc), do: {:cont, acc}
  defp frame({:headers, headers}, _acc), do: {:halt, {:ok, headers}}
  defp frame(_other, _acc), do: {:halt, {:error, :unexpected}}
end
