defmodule EngramWeb.WsTestClient do
  @moduledoc """
  A minimal RFC 6455 client for tests that need the real socket transport:
  a Bandit serving `EngramWeb.Endpoint`, so frames cross Bandit, the Phoenix
  socket (including its `:max_parse_heap_size` decode worker) and our
  serializer. `Phoenix.ChannelTest` has no transport process at all.
  """

  import ExUnit.Assertions

  @doc "Starts a Bandit on a free loopback port under the test supervisor."
  def start_bandit! do
    bandit =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: EngramWeb.Endpoint, port: 0, ip: :loopback, startup_log: false},
        id: make_ref()
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    port
  end

  @doc "Opens `/socket` (V2 serializer) and returns `{tcp_socket, transport_pid}`."
  def connect(port, token) do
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

  @doc "Sends one masked client text frame."
  def send_text(sock, payload) do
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

  @doc """
  Reads one unmasked server frame and returns `{:text, payload}` or
  `{:close, payload}` (opcode 8), or `{:error, reason}` if the TCP connection
  ends first.
  """
  def recv_frame(sock, timeout \\ 5_000) do
    with {:ok, <<_fin::1, _rsv::3, op::4, len7>>} <- :gen_tcp.recv(sock, 2, timeout),
         {:ok, len} <- payload_len(sock, len7, timeout),
         {:ok, payload} <- recv_exact(sock, len, timeout) do
      {if(op == 8, do: :close, else: :text), payload}
    end
  end

  @doc "Reads one server text frame (replies here are small)."
  def recv_text(sock) do
    assert {:text, payload} = recv_frame(sock)
    payload
  end

  defp payload_len(sock, 126, t),
    do: with({:ok, <<n::16>>} <- :gen_tcp.recv(sock, 2, t), do: {:ok, n})

  defp payload_len(sock, 127, t),
    do: with({:ok, <<n::64>>} <- :gen_tcp.recv(sock, 8, t), do: {:ok, n})

  defp payload_len(_sock, n, _t), do: {:ok, n}

  defp recv_exact(_sock, 0, _t), do: {:ok, ""}
  defp recv_exact(sock, len, t), do: :gen_tcp.recv(sock, len, t)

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
end
