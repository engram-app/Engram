defmodule Engram.TLS do
  @moduledoc """
  Post-quantum TLS key exchange status.

  OTP 29 makes the hybrid group `x25519mlkem768` (X25519 + ML-KEM-768,
  draft-ietf-tls-ecdhe-mlkem) the first TLS 1.3 group for every `:ssl` client, so Req/Finch,
  ExAws, Postgrex and the rest use it with no per-client options. That only
  holds when `:crypto` is linked against OpenSSL 3.5+ (Debian trixie, not
  bookworm): `:ssl` silently drops groups the linked crypto lacks and falls
  back to classical X25519. This module makes that fallback visible.
  """

  alias Engram.Logger.Metadata

  require Logger

  @doc """
  True when the linked OpenSSL can do ML-KEM-768, i.e. PQ key exchange is possible.

  Reads `:kems` from the full `:crypto.supports/0` list: `:crypto.supports(:kems)`
  raises FunctionClauseError before OTP 28, and this runs at boot.
  """
  @spec pq_available?(keyword()) :: boolean()
  def pq_available?(supports \\ :crypto.supports()),
    do: :mlkem768 in Keyword.get(supports, :kems, [])

  @doc "One boot line so prod logs prove (or disprove) PQ capability per deploy."
  def log_status do
    {message, metadata} = status_entry()
    Logger.info(message, metadata)
  end

  @doc false
  # The `:boot` category is what ships an :info line to Loki
  # (`Engram.Logger.Category.loki_ship?/2`); without it the line is dropped.
  def status_entry do
    openssl =
      case :crypto.info_lib() do
        [{_name, _num, version} | _] -> version
        _ -> "unknown"
      end

    {"tls_pq available=#{pq_available?()} first_group=#{hd(:ssl.groups(:default))} " <>
       "otp=#{:erlang.system_info(:otp_release)} openssl=#{openssl}",
     Metadata.with_category(:info, :boot, [])}
  end
end
