defmodule EngramWeb.Plugs.RequireSession do
  @moduledoc """
  Requires that the request is authenticated by a first-party session, not by a
  delegated credential. Use on routes that manage credentials or other
  account-wide primitives.

  Two credential kinds are rejected, for the same reason:

    * **API keys** — a key restricted to one vault must not be able to
      enumerate, create, or revoke other API keys for the same user.
    * **OAuth grants** — a third-party app holding a grant scoped to some
      vaults must not be able to mint an UNRESTRICTED API key for itself, nor
      revoke the user's other connections. Issuing yourself a broader
      credential than your grant is privilege escalation, so an all-vaults
      grant is rejected too: it is still a third-party app.

  Assumes `EngramWeb.Plugs.Auth` and `EngramWeb.Plugs.OAuthScopeEnforce` have
  already run. The OAuth grant is discriminated on its claims (`:oauth_scope`,
  the `scope` claim, or `:oauth_grant_id`, the `gid` claim) and NOT on "is this
  an internal JWT" — local/self-host session tokens and device-flow tokens are
  internal JWTs too, and blocking those would lock every self-host user out of
  their own settings page. Neither carries `scope` or `gid`; only an OAuth
  access token does. Both are checked because a grant row may hold a NULL
  scope, and its token then carries `gid` alone: keyed on `scope` only, such a
  token could PATCH its own grant to write everywhere.

  Device-flow (plugin) tokens are rejected too, for least privilege. The
  plugin only syncs notes, but its token sits on disk in the vault's plugin
  data and refreshes for 90 days. A copied token must not mint a permanent API
  key, read invoices, accept the ToS, approve device logins, or reach the admin
  plane. `DeviceFlow` stamps these tokens `cred: "device"`; `OAuthScopeEnforce`
  surfaces that as `:device_token`.

  The rejections carry distinct error codes so they stay separable in logs
  and in the client.

  ## Options

    * `allow_api_key: true` — let API keys through and reject only OAuth
      grants. For routes where a first-party API key is a legitimate caller
      but a third-party app never is (onboarding consent writes).
    * `allow_device_token: true` — also let the plugin's device-flow token
      through. Only for writes a copied token could abuse no further than
      the plugin itself (the rate-limited feedback box).
    * `allow_upload_link: true` — also let an upload-link session through
      (`Engram.Attachments.UploadLinks`). Only on the three direct upload
      routes; the resolver already refuses it everywhere else.
  """

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, opts) do
    cond do
      conn.assigns[:current_api_key] && !Keyword.get(opts, :allow_api_key, false) ->
        reject(conn, "api_key_not_allowed")

      conn.assigns[:oauth_scope] || conn.assigns[:oauth_grant_id] ->
        reject(conn, "oauth_grant_not_allowed")

      conn.assigns[:device_token] && !Keyword.get(opts, :allow_device_token, false) ->
        reject(conn, "device_token_not_allowed")

      conn.assigns[:upload_link] && !Keyword.get(opts, :allow_upload_link, false) ->
        reject(conn, "upload_link_not_allowed")

      true ->
        conn
    end
  end

  defp reject(conn, error) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(403, Engram.Json.encode!(%{error: error}))
    |> halt()
  end
end
