defmodule EngramWeb.LargeFrameCollectTest do
  @moduledoc """
  The Bandit connection process (the Phoenix socket transport) lets go of a
  large frame's bytes as soon as it has handled the frame.

  2026-12-13, prod: a web task's binary memory rose ~62 MB over 3 minutes of
  0.5-0.8 MB frames (crdt_create, catch-up), then fell in one step. A process
  frees an off-heap binary only when it garbage-collects, and a connection
  between frames allocates almost nothing, so it never collects: it keeps
  the raw frame, the unmasked copy and the decoded payload until Bandit
  hibernates it after 15 s idle, which a busy connection never is.

  Served through a real Bandit (the version in mix.lock) with the real
  endpoint, because the retention is Bandit's and Phoenix's, not ours:
  `Phoenix.ChannelTest` has no transport process at all.
  """
  use Engram.DataCase, async: false

  import Engram.ApiEntitlementHelpers, only: [lift_api_rps_cap!: 1]

  @frame_bytes 600_000

  setup do
    user = lift_api_rps_cap!(insert(:user))
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "large-frame")

    bandit =
      start_supervised!(
        {Bandit, plug: EngramWeb.Endpoint, port: 0, ip: :loopback, startup_log: false},
        id: make_ref()
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    %{port: port, token: api_key}
  end

  test "a connection releases a large frame right after handling it", ctx do
    {sock, conn} = ws_connect(ctx.port, ctx.token)

    # An unjoined topic: the transport decodes the whole frame, then replies
    # "unmatched topic". The bytes only ever lived in the connection.
    send_text(sock, big_frame(@frame_bytes))
    assert recv_text(sock) =~ "unmatched topic"

    bytes = held_settles_below(conn, div(@frame_bytes, 4))

    assert bytes < div(@frame_bytes, 4),
           "connection still holds #{bytes} bytes of a #{@frame_bytes}-byte frame"
  end

  test "a small frame does not force a collection", ctx do
    {sock, conn} = ws_connect(ctx.port, ctx.token)
    {:garbage_collection_info, before} = Process.info(conn, :garbage_collection_info)

    send_text(sock, big_frame(10_000))
    assert recv_text(sock) =~ "unmatched topic"

    {:garbage_collection_info, now} = Process.info(conn, :garbage_collection_info)
    # minor_gcs resets to 0 on every major (fullsweep) collection.
    assert now[:minor_gcs] >= before[:minor_gcs],
           "a 10 KB frame forced a full collection"
  end

  # ----- a minimal RFC 6455 client -----

  defp ws_connect(port, token) do
    before = transports()
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    key = Base.encode64(:crypto.strong_rand_bytes(16))

    :ok =
      :gen_tcp.send(sock, [
        "GET /socket/websocket?vsn=2.0.0&token=#{token} HTTP/1.1\r\n",
        "Host: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
      ])

    assert {:ok, "HTTP/1.1 101" <> _} = recv_headers(sock, "")
    [conn] = await_new_transport(before)
    {sock, conn}
  end

  defp recv_headers(sock, acc) do
    {:ok, data} = :gen_tcp.recv(sock, 0, 5_000)
    acc = acc <> data
    if String.contains?(acc, "\r\n\r\n"), do: {:ok, acc}, else: recv_headers(sock, acc)
  end

  defp transports do
    for pid <- Process.list(),
        match?({Phoenix.Socket, EngramWeb.UserSocket, _}, :proc_lib.get_label(pid)),
        into: MapSet.new(),
        do: pid
  end

  defp await_new_transport(before, tries \\ 100) do
    case MapSet.difference(transports(), before) |> MapSet.to_list() do
      [] when tries > 0 -> Process.sleep(10) && await_new_transport(before, tries - 1)
      new -> new
    end
  end

  # A V2 push to a topic nobody joined, padded to `bytes`.
  defp big_frame(bytes) do
    pad = String.duplicate("A", bytes)
    Jason.encode!([nil, "1", "crdt:none", "crdt_msg", %{"b64" => pad}])
  end

  defp send_text(sock, payload) do
    mask = :crypto.strong_rand_bytes(4)
    len = byte_size(payload)
    keystream = mask |> :binary.copy(div(len, 4) + 1) |> binary_part(0, len)

    header =
      cond do
        len < 126 -> <<1::1, 0::3, 1::4, 1::1, len::7>>
        len < 65_536 -> <<1::1, 0::3, 1::4, 1::1, 126::7, len::16>>
        true -> <<1::1, 0::3, 1::4, 1::1, 127::7, len::64>>
      end

    :ok = :gen_tcp.send(sock, [header, mask, :crypto.exor(payload, keystream)])
  end

  # One unmasked server text frame (replies here are small).
  defp recv_text(sock) do
    {:ok, <<_fin_op, len7>>} = :gen_tcp.recv(sock, 2, 5_000)

    len =
      case len7 do
        126 -> with {:ok, <<n::16>>} <- :gen_tcp.recv(sock, 2, 5_000), do: n
        127 -> with {:ok, <<n::64>>} <- :gen_tcp.recv(sock, 8, 5_000), do: n
        n -> n
      end

    {:ok, payload} = :gen_tcp.recv(sock, len, 5_000)
    payload
  end

  # ----- residency -----

  # Off-heap binary bytes `pid` still references (each binary once).
  defp held(pid) do
    {:binary, bins} = :erlang.process_info(pid, :binary)
    bins |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  end

  # Polls until `pid` holds less than `bound` bytes, well inside Bandit's
  # 15 s hibernate; returns the last reading.
  defp held_settles_below(pid, bound, deadline_ms \\ 2_000) do
    stop = System.monotonic_time(:millisecond) + deadline_ms

    Stream.repeatedly(fn -> held(pid) end)
    |> Enum.reduce_while(nil, fn bytes, _ ->
      cond do
        bytes < bound -> {:halt, bytes}
        System.monotonic_time(:millisecond) > stop -> {:halt, bytes}
        true -> Process.sleep(25) && {:cont, bytes}
      end
    end)
  end
end
