defmodule Engram.Auth.SessionInvalidator do
  @moduledoc """
  Force-disconnect every live WebSocket for a user.

  Phoenix sockets identify themselves via the `id/1` callback in
  `EngramWeb.UserSocket` — `"user_socket:\#{user_id}"`. Broadcasting the
  `"disconnect"` event on that topic tears down every socket assigned to
  that user, regardless of which token they connected with.

  Call this from any path that invalidates auth or alters entitlements
  that channels gate on:

    * API key revoke, refresh-token-family revoke, OAuth revoke
    * account self-delete, admin soft-delete, admin suspend
    * Clerk `user.deleted` and `session.revoked` webhooks
    * Paddle subscription cancel / tier downgrade

  Fire-and-forget. If no sockets are listening, `Phoenix.PubSub` drops it.
  """

  def disconnect_user(user_id) when is_binary(user_id) do
    _ = EngramWeb.Endpoint.broadcast("user_socket:#{user_id}", "disconnect", %{})
    :ok
  end

  @doc """
  After credentials were revoked or changed (`{cache_key, user_id}` pairs, as
  an `update_all ... select` returns them): once the caller's transaction
  commits, evicts each key from `cache` here and on every peer, so the
  credential's next use reads the new state, and disconnects each owner's
  live sockets, so a socket riding it reconnects through that check.
  Nothing revoked, nothing happens. Shared by OAuth grants
  (`Engram.OAuth.grants_changed/1`) and device families
  (`Engram.Auth.DeviceFlow.families_revoked/2`).

  `disconnect: false` evicts only, for a caller that kicks the owner itself
  once after revoking several kinds of credential, so a socket is not torn
  down twice for one revoke.
  """
  @spec credentials_revoked(atom(), [{term(), Ecto.UUID.t()}], keyword()) :: :ok
  def credentials_revoked(cache, pairs, opts \\ [])

  def credentials_revoked(_cache, [], _opts), do: :ok

  def credentials_revoked(cache, pairs, opts) do
    {keys, users} = Enum.unzip(pairs)
    :ok = Engram.Cache.evict_many(cache, Enum.uniq(keys))

    if Keyword.get(opts, :disconnect, true) do
      users = Enum.uniq(users)

      # Sockets carry no credential id, so this is per user (`UserSocket.id/1`):
      # the user's other sockets reconnect too, and every join re-checks.
      Engram.Repo.after_commit(fn -> Enum.each(users, &disconnect_user/1) end)
    end

    :ok
  end
end
