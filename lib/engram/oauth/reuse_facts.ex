defmodule Engram.OAuth.ReuseFacts do
  @moduledoc """
  What the rows say about a used refresh token that turned up again, for the
  log line and event of the family kill it causes (#2299). Diagnosis only:
  nothing here decides whether a token is accepted. How to read the values:
  `docs/context/mcp-oauth.md`, "Reading a reuse kill".
  """
  import Ecto.Query

  alias Engram.Logger.Metadata
  alias Engram.OAuth.RefreshToken
  alias Engram.Repo

  require Logger

  @typedoc """
  * `used_seconds_ago`: since the presented token was used; nil if it never was.
  * `successor`: whether a token minted from it was itself ever `used`.
  * `ip_matched`: `"true"`, `"false"` or `"unknown"`: the caller's IP against
    the one that received the first successor. Never the IP itself.

  Strings, not booleans: the text log formatter drops `false`.
  """
  @type t :: %{
          used_seconds_ago: non_neg_integer() | nil,
          successor: String.t(),
          ip_matched: String.t()
        }

  @doc """
  Reads the facts for `rt`, the row as locked by the rotation, whose
  transaction must be open. One plain SELECT (no lock) on
  `oauth_refresh_tokens_family_id_index`; none for a token never used, which
  has no successor. Never raises on a failed query: that runs under a
  savepoint, so the revoke in the same transaction still commits, and the
  values read `"unknown"`.
  """
  @spec read(RefreshToken.t(), String.t() | nil) :: t()
  def read(%RefreshToken{consumed_at: nil}, _ip),
    do: %{used_seconds_ago: nil, successor: "none", ip_matched: "unknown"}

  def read(%RefreshToken{} = rt, ip) do
    successors = successors(rt, ip)

    %{
      # Clamped: `consumed_at` is another node's clock.
      used_seconds_ago: max(DateTime.diff(DateTime.utc_now(), rt.consumed_at), 0),
      successor: successor(successors),
      ip_matched: ip_matched(successors)
    }
  end

  defp successor(:unknown), do: "unknown"
  defp successor([]), do: "none"
  defp successor(rows), do: if(Enum.any?(rows, &elem(&1, 0)), do: "used", else: "unused")

  # The first successor is the original rotation, the rest are grace
  # re-issues: the same comparison `oauth_refresh_grace_reissue` logs.
  defp ip_matched([{_used, matched} | _]) when is_boolean(matched), do: to_string(matched)
  defp ip_matched(_), do: "unknown"

  # `{used?, ip_matched?}` per successor, oldest first. SQL compares the IP
  # (NULL when either side is missing), so the stored one is never loaded.
  defp successors(rt, ip) do
    Repo.savepoint(fn ->
      Repo.all(
        from(r in RefreshToken,
          where: r.family_id == ^rt.family_id and r.parent_id == ^rt.id,
          order_by: [asc: r.inserted_at],
          select:
            {not is_nil(r.consumed_at), fragment("? = ?", r.last_used_ip, type(^ip, :string))}
        ),
        skip_tenant_check: true
      )
    end)
  rescue
    e ->
      Logger.warning(
        "oauth_reuse_facts_failed",
        Metadata.with_category(:warning, :lifecycle, reason: Metadata.safe_reason(e))
      )

      :unknown
  end
end
