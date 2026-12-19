defmodule Engram.Crypto.OneTimeToken do
  @moduledoc """
  The one minter for random bearer secrets stored only as a hash: password
  reset and invite tokens, refresh tokens (local auth, device flow, OAuth),
  OAuth client secrets and authorization codes, API keys, the self-host
  setup token and upload links.

  `raw/1` is the random part: `bytes` random bytes (default 32, 256 bits),
  URL-safe base64 without padding (43 characters for 32 bytes), after an
  optional `prefix`. `hash/1` is the at-rest digest, `Engram.Crypto.sha256_hex/1`.

  Deliberately two functions, not one returning `{raw, hash}`: API keys
  (`Accounts.hash_api_key/1`, a `"leveled:"` domain prefix) and the setup
  token (normalized before hashing) hash their own way and take `raw/1` only.
  """

  @default_bytes 32

  @doc "A fresh random secret: `prefix` plus `bytes` random bytes, URL-safe base64, no padding."
  @spec raw(keyword()) :: String.t()
  def raw(opts \\ []) do
    bytes = Keyword.get(opts, :bytes, @default_bytes)

    Keyword.get(opts, :prefix, "") <>
      Base.url_encode64(:crypto.strong_rand_bytes(bytes), padding: false)
  end

  @doc "The stored digest of a raw secret: lowercase hex SHA-256."
  @spec hash(iodata()) :: String.t()
  def hash(raw), do: Engram.Crypto.sha256_hex(raw)
end
