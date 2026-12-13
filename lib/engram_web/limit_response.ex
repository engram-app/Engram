defmodule EngramWeb.LimitResponse do
  @moduledoc """
  Standardized 402 emit helper. Use from controllers and plugs that
  enforce plan limits.

  Response shape (per `docs/superpowers/specs/2026-06-07-free-tier-launch-design.md` §4.5):

      %{
        "error" => "limit_exceeded",
        "reason" => "<machine_key>",
        "tier" => "free" | "starter" | "pro" | nil,
        "limit_key" => "<key>" | nil,
        "limit" => integer() | boolean() | nil,
        "current" => integer() | nil,
        "upgrade_url" => string() | nil
      }
  """
  import Plug.Conn

  @spec halt(
          Plug.Conn.t(),
          reason :: String.t(),
          limit_key :: atom() | nil,
          limit :: integer() | boolean() | nil,
          current :: integer() | nil
        ) :: Plug.Conn.t()
  def halt(conn, reason, limit_key, limit, current)
      when is_binary(reason) do
    user = conn.assigns[:current_user]
    body = body(user, reason, limit_key, limit, current)
    track(conn, user, limit_key || reason)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(402, Jason.encode!(body))
    |> Plug.Conn.halt()
  end

  @doc """
  The 402 body `halt/5` sends, for a response that carries it per item (the
  direct-upload batch routes answer one refusal per file in a 200).
  """
  @spec body(
          map() | nil,
          reason :: String.t(),
          limit_key :: atom() | nil,
          limit :: integer() | boolean() | nil,
          current :: integer() | nil
        ) :: map()
  def body(user, reason, limit_key, limit, current) when is_binary(reason) do
    %{
      "error" => "limit_exceeded",
      "reason" => reason,
      "tier" => tier_string(user),
      "limit_key" => limit_key && Atom.to_string(limit_key),
      "limit" => limit,
      "current" => current,
      # One reader of the config (`LimitCopy`), so an empty URL is nil on the
      # 402 the same as in the MCP refusal copy.
      "upgrade_url" => Engram.Billing.LimitCopy.upgrade_url()
    }
  end

  @doc "Records the limit hit `halt/5` records, for a per-item 402."
  @spec track(Plug.Conn.t(), map() | nil, atom() | String.t()) :: :ok
  def track(_conn, nil, _key), do: :ok

  def track(conn, user, key) do
    Engram.Analytics.track_limit_hit(user, key, %{
      surface: EngramWeb.RequestMeta.surface(conn.assigns)
    })

    :ok
  end

  defp tier_string(nil), do: nil
  defp tier_string(user), do: user |> Engram.Billing.tier() |> Atom.to_string()
end
