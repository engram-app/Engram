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
  import EngramWeb.WsTestClient, only: [send_text: 2, recv_text: 1]

  alias EngramWeb.WsTestClient

  # Over the 625 KB (max_parse_heap_size / 16) at which Phoenix decodes in a
  # worker, so this covers the worker path, not only the in-transport decode.
  @frame_bytes 1_000_000

  setup do
    user = lift_api_rps_cap!(insert(:user))
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "large-frame")
    %{port: EngramWeb.TestBandit.start!(), token: api_key}
  end

  test "a connection releases a large frame right after handling it", ctx do
    {sock, conn} = WsTestClient.connect(ctx.port, ctx.token)

    # An unjoined topic: the transport decodes the whole frame, then replies
    # "unmatched topic". The bytes only ever lived in the connection.
    send_text(sock, big_frame(@frame_bytes))
    assert recv_text(sock) =~ "unmatched topic"

    bytes = held_settles_below(conn, div(@frame_bytes, 4))

    assert bytes < div(@frame_bytes, 4),
           "connection still holds #{bytes} bytes of a #{@frame_bytes}-byte frame"
  end

  test "a small frame does not force a collection", ctx do
    {sock, conn} = WsTestClient.connect(ctx.port, ctx.token)
    {:garbage_collection_info, before} = Process.info(conn, :garbage_collection_info)

    send_text(sock, big_frame(10_000))
    assert recv_text(sock) =~ "unmatched topic"

    {:garbage_collection_info, now} = Process.info(conn, :garbage_collection_info)
    # minor_gcs resets to 0 on every major (fullsweep) collection.
    assert now[:minor_gcs] >= before[:minor_gcs],
           "a 10 KB frame forced a full collection"
  end

  # A V2 push to a topic nobody joined, padded to `bytes`.
  defp big_frame(bytes) do
    pad = String.duplicate("A", bytes)
    Jason.encode!([nil, "1", "crdt:none", "crdt_msg", %{"b64" => pad}])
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
