defmodule Engram.TLS do
  @moduledoc """
  Post-quantum TLS key exchange status.

  OTP 29 makes the hybrid group `x25519mlkem768` (X25519 + ML-KEM-768,
  RFC 10024) the first TLS 1.3 group for every `:ssl` client, so Req/Finch,
  ExAws, Postgrex and the rest use it with no per-client options. That only
  holds when `:crypto` is linked against OpenSSL 3.5+ (Debian trixie, not
  bookworm): `:ssl` silently drops groups the linked crypto lacks and falls
  back to classical X25519. This module makes that fallback visible.
  """

  require Logger

  @doc "True when the linked OpenSSL can do ML-KEM-768, i.e. PQ key exchange is possible."
  @spec pq_available?() :: boolean()
  def pq_available?, do: :mlkem768 in :crypto.supports(:kems)

  @doc "One boot line so prod logs prove (or disprove) PQ capability per deploy."
  def log_status do
    openssl =
      case :crypto.info_lib() do
        [{_name, _num, version} | _] -> version
        _ -> "unknown"
      end

    Logger.info(
      "tls_pq available=#{pq_available?()} first_group=#{hd(:ssl.groups(:default))} " <>
        "otp=#{:erlang.system_info(:otp_release)} openssl=#{openssl}"
    )
  end
end
