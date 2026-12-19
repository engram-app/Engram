defmodule Engram.Http.PinnedFetchTest do
  @moduledoc """
  The shared pinned transport (`Engram.Http.PinnedFetch`), against raw local
  sockets: what the CIMD fetcher and the ChatGPT file import both rely on.
  The CIMD behaviour on top of it stays covered by
  `Engram.OAuth.Cimd.HttpFetcherTest`.
  """
  use ExUnit.Case, async: false

  alias Engram.Http.PinnedFetch

  # One connection served by `serve`, a fun given the accepted socket.
  defp server(serve) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    test = self()

    pid =
      spawn(fn ->
        {:ok, socket} = :gen_tcp.accept(listen)
        {:ok, request} = :gen_tcp.recv(socket, 0)
        send(test, {:request, request})
        serve.(socket)
      end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      :gen_tcp.close(listen)
    end)

    port
  end

  defp run(port, idle_ms, budget_ms \\ 5_000) do
    uri = URI.parse("http://127.0.0.1:#{port}/f")
    deadline = PinnedFetch.now_ms() + budget_ms

    {:ok, conn} = PinnedFetch.connect(uri, {127, 0, 0, 1}, "files.example.com", 1_000)
    {:ok, conn, ref} = PinnedFetch.request(conn, "GET", uri, "files.example.com", [])

    result =
      PinnedFetch.fold(
        conn,
        ref,
        [],
        fn
          :done, acc -> {:halt, {:ok, Enum.reverse(acc)}}
          frame, acc -> {:cont, [frame | acc]}
        end,
        deadline,
        idle_ms
      )

    PinnedFetch.close(conn)
    result
  end

  test "hands every frame to the callback in order and sends the pinned host header" do
    port =
      server(fn s ->
        :gen_tcp.send(s, "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhello")
        Process.sleep(500)
      end)

    assert {:ok, [{:status, 200}, {:headers, headers}, {:data, "hello"}]} = run(port, 1_000)
    assert PinnedFetch.header(headers, "content-length") == ["5"]
    assert_received {:request, request}
    assert request =~ "host: files.example.com"
  end

  test "a body that stops for longer than the idle timeout fails at the idle timeout" do
    port =
      server(fn s ->
        :gen_tcp.send(s, "HTTP/1.1 200 OK\r\ncontent-length: 50\r\n\r\nabc")
        Process.sleep(5_000)
      end)

    {micros, result} = :timer.tc(fn -> run(port, 200) end)
    assert {:error, {:transport_error, :recv, :timeout}} = result
    assert micros < 2_000_000
  end

  test "bounded/2 kills an attempt at its budget and reports the last phase" do
    {micros, result} =
      :timer.tc(fn ->
        PinnedFetch.bounded(
          fn phase ->
            phase.(:recv)
            Process.sleep(10_000)
          end,
          200
        )
      end)

    assert {:timeout, :recv} = result
    assert micros < 1_000_000
  end

  # An Oban job killed at its timeout (or cancelled) must not leave its pull
  # streaming and uploading parts for the rest of the budget (up to 50 min).
  test "bounded/2 kills the attempt when its caller dies" do
    test = self()

    caller =
      spawn(fn ->
        PinnedFetch.bounded(
          fn _phase ->
            send(test, {:attempt, self()})
            Process.sleep(10_000)
          end,
          10_000
        )
      end)

    assert_receive {:attempt, attempt}, 1_000
    ref = Process.monitor(attempt)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^attempt, _}, 1_000
  end

  test "bounded/2 turns a crash into an exit, never a crash of the caller" do
    assert {:exit, nil, _} = PinnedFetch.bounded(fn _phase -> raise "boom" end, 1_000)
  end

  test "candidates/1 pins one URL per validated address" do
    target = %{
      url: "https://files.example.com/a?b=1",
      host: "files.example.com",
      ips: [{1, 2, 3, 4}]
    }

    assert [{"https://1.2.3.4/a?b=1", {1, 2, 3, 4}}] = PinnedFetch.candidates(target)
  end

  test "reason_of/1 never renders a message that could echo a URL" do
    assert PinnedFetch.reason_of(%{reason: :econnrefused}) == :econnrefused
    assert PinnedFetch.reason_of(%{reason: {:tls_alert, ~c"bad https://x"}}) == :tls_alert
    assert PinnedFetch.reason_of("https://secret.example/path") == :unknown
  end
end
