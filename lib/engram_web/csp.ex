defmodule EngramWeb.CSP do
  @moduledoc """
  Content-Security-Policy header builder, computed from runtime config.

  Each external integration (Clerk auth, Paddle billing, Cloudflare
  Turnstile, ...) contributes its own host allowlist, listed once in
  the shared policy file below. No CSP edit required when a Clerk
  custom-domain operator deploys to a new tenant zone: the host is
  derived from `:engram, :clerk_issuer` at request time.

  ## Why runtime, not compile-time

  The legacy implementation stored the full CSP string in a module
  attribute (`@csp_policy`) so it was baked into the BEAM at compile
  time. That made custom-domain Clerk impossible: the issuer host
  isn't known until `runtime.exs` reads `CLERK_ISSUER` at boot, after
  modules are already compiled. Pulling the lookup into `header/0`
  costs ~µs per request — Phoenix's existing header pipeline does
  similar map merges on every response.

  ## One policy, two servers

  The directives and every integration's hosts live in
  `frontend/scripts/csp-policy.json`, which the saas build also reads to write
  the Cloudflare `_headers` for app.engram.page. This module adds what only the
  Phoenix-served SPA knows: the Clerk Frontend API host from
  `:engram, :clerk_issuer` (staging's dev instance, a self-hoster's tenant,
  never a `*.clerk.accounts.dev` wildcard) and the per-request script nonce.

  `script-src` has no `'unsafe-inline'`: `EngramWeb.SpaController` puts the
  nonce on the runtime-config script and on index.html's own inline script.

  ## Test contract

  - `EngramWeb.CSPTest` asserts the function-of-env-var behaviour:
    given `:clerk_issuer`, the rendered header contains the host in
    `script-src` / `connect-src` / `frame-src`. The test does not
    pin the literal CSP string — that would fossilize the policy.
  """

  @policy_path Path.expand("../../frontend/scripts/csp-policy.json", __DIR__)
  @external_resource @policy_path
  @policy @policy_path |> File.read!() |> Jason.decode!()

  @base @policy["base"]
  @report_only_base Map.merge(@base, @policy["report_only_overrides"])
  @clerk_directives @policy["clerk_directives"]
  @integrations Map.values(@policy["integrations"])
  @directive_order @policy["directive_order"]

  @doc """
  Render the enforced Content-Security-Policy header value.

  `nonce` (base64, fresh per request) is added to `script-src` as
  `'nonce-<nonce>'`; pass `nil` when the response carries no inline script.
  Empty directives are dropped from the output entirely.
  """
  @spec header(String.t() | nil) :: String.t()
  def header(nonce \\ nil), do: build(@base, nonce)

  @doc """
  Render the stricter Report-Only policy sent next to the enforced one
  (`style-src` without `'unsafe-inline'`, see `report_only_overrides` in the
  policy file). Same hosts, same nonce.
  """
  @spec report_only_header(String.t() | nil) :: String.t()
  def report_only_header(nonce \\ nil), do: build(@report_only_base, nonce)

  @doc "A fresh nonce for one response: 128 random bits, base64."
  @spec nonce() :: String.t()
  def nonce, do: 16 |> :crypto.strong_rand_bytes() |> Base.encode64()

  defp build(base, nonce) do
    clerk = Map.new(@clerk_directives, &{&1, clerk_custom_domain_host()})
    nonce_src = if nonce, do: %{"script-src" => ["'nonce-#{nonce}'"]}, else: %{}

    [clerk | @integrations]
    |> Kernel.++([nonce_src, %{"connect-src" => storage_origins()}])
    |> Enum.reduce(base, &merge_directives/2)
    |> render()
  end

  defp merge_directives(addition, acc) do
    Map.merge(acc, addition, fn _directive, base, more ->
      Enum.uniq(base ++ more)
    end)
  end

  defp render(directives) do
    @directive_order
    |> Enum.flat_map(fn name ->
      case Map.get(directives, name, []) do
        [] -> []
        sources -> [Enum.join([name | sources], " ")]
      end
    end)
    |> Enum.join("; ")
  end

  @doc """
  Direct attachment transfer: the browser PUTs and GETs presigned storage
  URLs itself, so their origin is a `connect-src` (only when the store
  presigns; database storage has no such URLs). The web app's policy and the
  MCP upload widget's `connectDomains` both list it.
  """
  @spec storage_origins() :: [String.t()]
  def storage_origins do
    case Engram.Storage.adapter() do
      Engram.Storage.S3 -> [Engram.Storage.S3.presign_origin()]
      _other -> []
    end
  end

  # Clerk Frontend API host, derived from `:engram, :clerk_issuer`, which
  # `runtime.exs` populates from `CLERK_ISSUER`: `clerk.engram.page` for a
  # custom domain, `<name>.clerk.accounts.dev` for a dev instance (staging).
  # Only that one host is trusted, never a wildcard over every Clerk tenant.
  defp clerk_custom_domain_host do
    case Application.get_env(:engram, :clerk_issuer) do
      nil ->
        []

      "" ->
        []

      url when is_binary(url) ->
        url
        |> String.trim()
        |> String.trim_trailing("/")
        |> URI.parse()
        |> case do
          %URI{host: host, scheme: scheme}
          when is_binary(host) and host != "" and scheme in ["http", "https"] ->
            ["https://#{host}"]

          _ ->
            []
        end
    end
  end
end
