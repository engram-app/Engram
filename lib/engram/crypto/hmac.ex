defmodule Engram.Crypto.HMAC do
  @moduledoc """
  Stable hashing for use in telemetry, logs, and other low-trust observability
  surfaces where a raw id (a `user_id` or a note id) must not leak.

  Distinct from per-user filter keys (`Engram.Crypto.dek_filter_key/1`) and
  domain HMAC subkeys used inside the encryption envelope — this module's
  key is a single global secret used to obscure ids in metric labels and log
  lines.

  One stored use depends on the key staying the same:
  `Engram.Accounts.DeletedIdentities` keeps hashed Clerk ids for up to two days.
  A changed key makes those rows stop matching.
  """

  @doc """
  Stable hex HMAC of a user id, for use in telemetry / logs.

  Same input → same output, so metric labels remain joinable across events.
  The key is loaded from `Application.fetch_env!(:engram, :hmac_key_user_id)`
  — set per environment. In tests + dev, a fixed throwaway key is fine; in
  prod it MUST be a high-entropy secret distinct from any encryption key.
  """
  # `users.id` is now uuid (Phase B of the PG18+UUIDv7 rework). The binary-only
  # guard is intentional: anything else would mean a caller passed something
  # other than a user PK, and we want that to fail loudly rather than silently
  # hash the wrong value.
  @spec hash_user_id(String.t()) :: String.t()
  def hash_user_id(user_id) when is_binary(user_id), do: hash_id(user_id)

  @doc """
  Stable hex HMAC of any row id (a note id, say), same key and digest as
  `hash_user_id/1`, so a log line can name a row without leaking it.
  """
  @spec hash_id(String.t()) :: String.t()
  def hash_id(id) when is_binary(id) do
    key = Application.fetch_env!(:engram, :hmac_key_user_id)

    :crypto.mac(:hmac, :sha256, key, id)
    |> Base.encode16(case: :lower)
  end
end
