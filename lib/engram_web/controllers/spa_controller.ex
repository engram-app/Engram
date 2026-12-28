defmodule EngramWeb.SpaController do
  use EngramWeb, :controller

  # Inline <script> tags in index.html (the theme bootstrap) are rewritten
  # once, at cache time, to carry this placeholder; each response swaps in its
  # own CSP nonce (`conn.assigns.csp_nonce`, minted by the router's
  # `put_csp_header`). Only attribute-less `<script>` tags are inline; module
  # and src scripts load from 'self' and need no nonce.
  @nonce_placeholder "__ENGRAM_CSP_NONCE__"

  # sobelow_skip ["XSS.SendResp"]
  def index(conn, _params) do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(200, injected_html(conn.assigns[:csp_nonce]))
  end

  defp injected_html(nonce) do
    {pre, post} = cached_split()
    attr = if nonce, do: ~s( nonce="#{nonce}"), else: ""

    String.replace(pre <> config_script() <> post, ~s( nonce="#{@nonce_placeholder}"), attr)
  end

  # Cache the split around </head> so each request only interpolates
  # the (cheap) config script. Config changes are picked up on every
  # request since we never cache the rendered output.
  #
  # In :dev/:test the cache is disabled (see config/dev.exs) so a
  # `vite build` rewriting priv/static/app/index.html with new asset
  # hashes is picked up on the next request without restarting Phoenix.
  defp cached_split do
    if cache_enabled?() do
      case :persistent_term.get({__MODULE__, :split}, nil) do
        nil ->
          split = build_split()
          :persistent_term.put({__MODULE__, :split}, split)
          split

        cached ->
          cached
      end
    else
      build_split()
    end
  end

  defp cache_enabled? do
    Application.get_env(:engram, :spa_cache_enabled?, true)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp build_split do
    path = Application.app_dir(:engram, "priv/static/app/index.html")
    html = File.read!(path)

    html = String.replace(html, "<script>", ~s(<script nonce="#{@nonce_placeholder}">))

    case String.split(html, "</head>", parts: 2) do
      [pre, rest] -> {pre, "</head>" <> rest}
      [_] -> raise "SPA index.html missing </head> — cannot inject runtime config (#{path})"
    end
  end

  defp config_script do
    provider =
      case Application.get_env(:engram, :auth_provider, :local) do
        :local ->
          "local"

        :clerk ->
          "clerk"

        other ->
          # noqa: T3.0.6 — boot-time raise; value is an app config atom, never user input.
          # noqa: T3.0.6
          raise "Invalid :auth_provider config: #{inspect(other)}"
      end

    # Self-host only — embed the bootstrap probe so the sign-in/sign-up
    # pages render mode-aware UI on first paint (no fetch round-trip,
    # no default→correct flash). Clerk gets nil; the frontend falls back
    # to the public /api/auth/bootstrap endpoint when this is missing
    # (Vite dev server, version skew).
    bootstrap =
      if provider == "local" do
        %{
          bootstrap_pending: Engram.Instance.bootstrap_pending?(),
          registration_mode: Engram.Instance.registration_mode()
        }
      end

    config = %{
      authProvider: provider,
      clerkPublishableKey: Application.get_env(:engram, :clerk_publishable_key, ""),
      billingEnabled: Application.get_env(:engram, :billing_enabled, false) == true,
      bootstrap: bootstrap
    }

    json =
      config
      |> Engram.Json.encode!()
      |> String.replace("</", "<\\/")
      |> String.replace("<!--", "<\\!--")

    ~s[<script nonce="#{@nonce_placeholder}">window.__ENGRAM_CONFIG__=#{json};</script>]
  end
end
