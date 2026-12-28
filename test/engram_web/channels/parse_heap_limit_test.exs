defmodule EngramWeb.ParseHeapLimitTest do
  @moduledoc """
  Phoenix 1.8.19 decodes every inbound frame over `max_parse_heap_size / 16`
  words in a worker whose heap is capped at `:max_parse_heap_size` (default
  4_000_000 words = 32 MB). A decode that needs more is killed and the
  SOCKET CLOSES, so a legitimate frame near our 8 MB `max_frame_size` must
  decode well under that cap.

  Two worst legitimate shapes near the frame cap, sent through a real Bandit
  and the real `/socket` transport and serializer:

    * many small JSON objects (a long batch of note-sized maps): the term
      tree lives on the decode heap, several times its wire size;
    * one base64 CRDT string: a refc binary, off heap, so it barely counts.

  Each must be decoded and routed (the "unmatched topic" reply proves the
  transport got a decoded message) with the socket still open after.
  """
  use Engram.DataCase, async: false

  import Engram.ApiEntitlementHelpers, only: [lift_api_rps_cap!: 1]
  import EngramWeb.WsTestClient, only: [send_text: 2, recv_text: 1, recv_frame: 2]

  alias EngramWeb.WsTestClient

  # Just under the endpoint's `max_frame_size: 8_000_000`.
  @frame_bytes 7_900_000
  @word :erlang.system_info(:wordsize)

  setup do
    user = lift_api_rps_cap!(insert(:user))
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "parse-heap")
    %{port: EngramWeb.TestBandit.start!(), token: api_key}
  end

  test "the frame under test is near the transport's frame cap" do
    assert byte_size(many_objects_frame()) in 7_600_000..8_000_000
    assert byte_size(single_b64_frame()) in 7_600_000..8_000_000
  end

  for {name, builder} <- [
        {"many small JSON objects", :many_objects_frame},
        {"one base64 CRDT string", :single_b64_frame}
      ] do
    test "a ~8 MB frame of #{name} is decoded and the socket stays open", ctx do
      frame = unquote(builder)()
      {sock, conn} = WsTestClient.connect(ctx.port, ctx.token)
      ref = Process.monitor(conn)

      send_text(sock, frame)

      reply = recv_text(sock)
      assert reply =~ "unmatched topic", "expected the decoded push to be routed, got #{reply}"

      # The connection still serves frames after the big one.
      send_text(sock, ~s([null,"2","phoenix","heartbeat",{}]))
      assert recv_text(sock) =~ ~s("status":"ok")
      refute_received {:DOWN, ^ref, :process, ^conn, _}
    end

    test "decoding a ~8 MB frame of #{name} keeps 2x headroom under max_parse_heap_size" do
      frame = unquote(builder)()

      %{peak_bytes: peak, result: msg} =
        Engram.ProcessPeak.run(fn ->
          EngramWeb.MeteredSerializer.decode!(frame, opcode: :text)
        end)

      assert msg.topic == "crdt:none"
      limit_bytes = parse_heap_limit_words() * @word

      assert peak * 2 <= limit_bytes,
             "decode peaked at #{div(peak, 1_048_576)} MB of heap; " <>
               "max_parse_heap_size allows #{div(limit_bytes, 1_048_576)} MB"
    end
  end

  # `ProcessPeak` reads the heap before and after a collection; the VM's cap
  # also counts the copy made during one. So this decodes under a real cap,
  # below the socket's, as Phoenix's worker does.
  test "a ~8 MB frame of many small JSON objects decodes under 3/4 of the cap" do
    frame = many_objects_frame()
    size = div(parse_heap_limit_words() * 3, 4)

    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          exit({:topic, EngramWeb.MeteredSerializer.decode!(frame, opcode: :text).topic})
        end,
        [
          :monitor,
          min_heap_size: min(div(byte_size(frame), 4), div(size, 8)),
          max_heap_size: %{size: size, kill: true, error_logger: false}
        ]
      )

    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 10_000
    assert reason == {:topic, "crdt:none"}
  end

  test "a frame whose decode outgrows max_parse_heap_size closes the socket", ctx do
    # The guard itself: one-byte list elements cost a 16-byte cons cell each,
    # so a frame this size needs far more heap than any limit we configure.
    # Proves the limit is wired to this socket (and the tests above would
    # see a close, not a reply, if a legitimate frame tripped it).
    {sock, _conn} = WsTestClient.connect(ctx.port, ctx.token)
    n = div(@frame_bytes, 2)
    body = IO.iodata_to_binary(["[", List.duplicate("0,", n - 1), "0]"])
    send_text(sock, ~s([null,"1","crdt:none","crdt_msg",{"ops":#{body}}]))

    assert recv_until_closed(sock) in [:close, :closed]
  end

  # ----- frames -----

  # A V2 push of note-sized maps, the densest legitimate term tree per wire
  # byte a client could batch into one frame.
  def many_objects_frame do
    note = fn i ->
      %{
        "doc_id" => uuid(i),
        "path" => "Projects/Area #{rem(i, 97)}/Note #{i}.md",
        "seq" => i,
        "deleted" => false
      }
    end

    one = byte_size(Jason.encode!(note.(100_000))) + 1
    count = div(@frame_bytes - 64, one)
    Jason.encode!([nil, "1", "crdt:none", "crdt_msg", %{"notes" => Enum.map(1..count, note)}])
  end

  # A V2 crdt_msg carrying one big Yjs update as base64.
  def single_b64_frame do
    raw = :crypto.strong_rand_bytes(div((@frame_bytes - 128) * 3, 4))

    Jason.encode!([
      nil,
      "1",
      "crdt:none",
      "crdt_msg",
      %{"doc_id" => uuid(1), "b64" => Base.encode64(raw)}
    ])
  end

  defp uuid(i) do
    <<a::32, b::16, c::16, d::16, e::48>> = <<i::128>>

    :io_lib.format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b", [a, b, c, d, e])
    |> IO.iodata_to_binary()
  end

  # What the mounted /socket actually runs with: the endpoint's socket
  # option if set, else Phoenix's default (4_000_000 words).
  defp parse_heap_limit_words do
    {_path, _handler, opts} =
      Enum.find(EngramWeb.Endpoint.__sockets__(), fn {path, _, _} -> path == "/socket" end)

    get_in(opts, [:websocket, :max_parse_heap_size]) || Keyword.get(opts, :max_parse_heap_size) ||
      4_000_000
  end

  # Skips any text frames; returns how the connection ended.
  defp recv_until_closed(sock) do
    case recv_frame(sock, 10_000) do
      {:text, _} -> recv_until_closed(sock)
      {:close, _} -> :close
      {:error, reason} -> reason
    end
  end
end
