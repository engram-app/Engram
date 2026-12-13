defmodule EngramWeb.EgressMeter do
  @moduledoc """
  Counts the reply bytes of every HTTP response, per account and in total.

  Hooked on Bandit's `[:bandit, :request, :stop]`, which fires after the
  response is written, with the byte counts Bandit kept while writing it. So
  the cost per request is a map read, one telemetry event and one ETS
  `update_counter`: no body is measured, nothing waits on it, and it sees
  every route (MCP, REST, sync, web) in one place.

  Two sizes per reply:

    * `bytes`: the body as written to the socket, after any compression
      (Bandit's `resp_body_bytes`). That is what leaves our origin towards
      Cloudflare and what AWS egress bills, minus headers and TLS framing.
      Cloudflare's own leg to the client is not ours to measure here.
    * `body_bytes`: the uncompressed body. A plug that compresses the body
      itself records the original size with `put_body_bytes/2`; when Bandit
      compresses (self-host), it reports `resp_uncompressed_body_bytes`;
      otherwise the two sizes are equal.

  Where it goes:

    * `[:engram, :egress, :response]` with `%{bytes, body_bytes}` and
      `%{surface}`, for the fleet totals in `Engram.PromEx.Egress`. `surface`
      is bounded: `mcp` (the MCP route, whatever the credential), else the
      credential's surface (`EngramWeb.RequestMeta.surface/1`: `api`,
      `obsidian_sync`, `web`), or `anon` with no account.
    * per account: `Engram.Abuse.OriginStats.record_bytes/4`, a daily row per
      account and client class, which reports heavy accounts.

  A WebSocket upgrade (101) is skipped: channel frames after it are counted
  by `EngramWeb.MeteredSerializer`, not per account.

  A telemetry handler that raises is detached for good, so nothing here
  raises: every read has a default and `record_bytes/4` never raises.
  """

  alias Engram.Abuse.OriginStats
  alias EngramWeb.RequestMeta

  @handler_id :engram_egress_meter
  @event [:bandit, :request, :stop]
  @body_bytes_key :engram_resp_body_bytes

  @doc "Attach (or re-attach) the handler. Idempotent."
  def attach do
    _ = :telemetry.detach(@handler_id)
    :ok = :telemetry.attach(@handler_id, @event, &__MODULE__.handle_event/4, nil)
  end

  @doc """
  For a plug that compresses a reply body itself: records the uncompressed
  size, so the meter can count both. Call it where the body is swapped.
  """
  @spec put_body_bytes(Plug.Conn.t(), non_neg_integer()) :: Plug.Conn.t()
  def put_body_bytes(conn, bytes) when is_integer(bytes) and bytes >= 0,
    do: Plug.Conn.put_private(conn, @body_bytes_key, bytes)

  @doc false
  def handle_event(@event, measurements, %{conn: %Plug.Conn{status: status} = conn}, _config)
      when status != 101 do
    bytes = int(measurements, :resp_body_bytes, 0)

    body_bytes =
      case conn.private do
        %{@body_bytes_key => n} when is_integer(n) -> n
        _ -> int(measurements, :resp_uncompressed_body_bytes, bytes)
      end

    :telemetry.execute(
      [:engram, :egress, :response],
      %{bytes: bytes, body_bytes: body_bytes},
      %{surface: surface(conn)}
    )

    case conn.assigns do
      %{current_user: %{id: id}} when is_binary(id) ->
        ua = conn |> Plug.Conn.get_req_header("user-agent") |> List.first()
        OriginStats.record_bytes(id, ua, bytes, body_bytes)

      _ ->
        :ok
    end
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  defp int(map, key, default) do
    case map do
      %{^key => n} when is_integer(n) and n >= 0 -> n
      _ -> default
    end
  end

  defp surface(%Plug.Conn{private: %{phoenix_controller: EngramWeb.McpController}}), do: "mcp"

  defp surface(%Plug.Conn{assigns: %{current_user: %{}} = assigns}),
    do: RequestMeta.surface(assigns)

  defp surface(_conn), do: "anon"
end
