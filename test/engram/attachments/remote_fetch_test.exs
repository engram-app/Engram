defmodule Engram.Attachments.RemoteFetchTest do
  @moduledoc """
  The ChatGPT file pull's transport rules (spec 2026-12-18 sections 7.3,
  8.1 and 8.2), against raw local sockets. Loopback is what the guard would
  (correctly) refuse, so transport tests hand `stream/4` a `resolve` that
  pins an allowlisted name to 127.0.0.1, exactly the shape the guard
  returns; the guard decisions themselves run through the real
  `SsrfGuard` with a stub resolver.
  """
  use ExUnit.Case, async: false

  alias Engram.Attachments.RemoteFetch

  @host "files.oaiusercontent.com"

  setup do
    prev = Application.get_env(:engram, :openai_file_hosts)
    Application.put_env(:engram, :openai_file_hosts, [@host, "cdn.oaiusercontent.com"])
    on_exit(fn -> Application.put_env(:engram, :openai_file_hosts, prev) end)
  end

  # A server answering each accepted connection with the next response of
  # `responses` (raw bytes, or a fun given the socket). Every request it
  # reads is sent to the test as `{:request, raw}`.
  defp server(responses) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    test = self()

    pid =
      spawn(fn ->
        for response <- responses do
          {:ok, socket} = :gen_tcp.accept(listen)
          {:ok, request} = :gen_tcp.recv(socket, 0)
          send(test, {:request, request})

          if is_function(response, 1),
            do: response.(socket),
            else: :gen_tcp.send(socket, response)
        end

        Process.sleep(30_000)
      end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      :gen_tcp.close(listen)
    end)

    port
  end

  # Pins any allowlisted URL to the local server, as the guard pins to the
  # address it validated; anything else goes through the real rules.
  defp pin_to(port, counter \\ nil) do
    fn url ->
      if counter, do: Agent.update(counter, &(&1 + 1))
      uri = URI.parse(url)

      if uri.host in RemoteFetch.allowed_hosts() and uri.scheme == "https" do
        path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

        {:ok,
         %{
           url: "http://127.0.0.1:#{port}#{path}",
           host: uri.host,
           ip: {127, 0, 0, 1},
           ips: [{127, 0, 0, 1}]
         }}
      else
        RemoteFetch.resolve(url, getaddrs: fn _, _ -> {:ok, [{10, 0, 0, 5}]} end)
      end
    end
  end

  # Collects the body, answering `{:ok, body, meta}` on done.
  defp collect(port, opts \\ []) do
    RemoteFetch.stream(
      "https://#{@host}/file-abc?sig=secret",
      Keyword.merge([cap: 1_000, resolve: pin_to(port)], opts),
      %{meta: nil, body: ""},
      fn
        {:headers, meta}, acc -> {:cont, %{acc | meta: meta}}
        {:data, d}, acc -> {:cont, %{acc | body: acc.body <> d}}
        {:done, _n}, acc -> {:halt, {:ok, acc.body, acc.meta}}
      end
    )
  end

  defp ok(body, extra \\ ""),
    do: "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(body)}\r\n#{extra}\r\n#{body}"

  describe "the guard and the allowlist (no DNS for off-list hosts)" do
    test "refuses every shape the guard refuses, and off-list hosts" do
      for {url, reason} <- [
            {"http://#{@host}/f", :not_https},
            {"https://#{@host}:8443/f", :unsupported_port},
            {"https://u@#{@host}/f", :userinfo_present},
            {"https://169.254.169.254/latest/meta-data/", :host_not_allowed},
            {"https://evil.example.com/f", :host_not_allowed},
            {"https://#{@host}.evil.com/f", :host_not_allowed}
          ] do
        assert {:error, ^reason} =
                 RemoteFetch.resolve(url, getaddrs: fn _, _ -> flunk("resolved #{url}") end)
      end

      assert :ok = RemoteFetch.validate("https://#{@host}/f?sig=1")
      assert :ok = RemoteFetch.validate("https://FILES.OAIUSERCONTENT.COM/f")
    end

    test "an allowlisted name resolving to a private address is refused" do
      assert {:error, :private_address} =
               RemoteFetch.resolve("https://#{@host}/f",
                 getaddrs: fn _, _ -> {:ok, [{10, 0, 0, 5}]} end
               )
    end

    test "a split public and private answer refuses the whole name" do
      getaddrs = fn
        _, :inet -> {:ok, [{20, 1, 2, 3}, {127, 0, 0, 1}]}
        _, :inet6 -> {:error, :nxdomain}
      end

      assert {:error, :private_address} =
               RemoteFetch.resolve("https://#{@host}/f", getaddrs: getaddrs)
    end

    test "DNS rebinding: the fetch dials the first pinned address and never re-resolves" do
      {:ok, answers} = Agent.start_link(fn -> [[{20, 1, 2, 3}], [{127, 0, 0, 1}]] end)

      getaddrs = fn
        _, :inet -> {:ok, Agent.get_and_update(answers, fn [a | rest] -> {a, rest ++ [a]} end)}
        _, :inet6 -> {:error, :nxdomain}
      end

      assert {:ok, target} = RemoteFetch.resolve("https://#{@host}/f", getaddrs: getaddrs)
      assert target.ip == {20, 1, 2, 3}
      assert target.url == "https://20.1.2.3/f"
      assert target.host == @host

      # The transport resolves once per hop and connects to what it got.
      {:ok, calls} = Agent.start_link(fn -> 0 end)
      port = server([ok("hello")])

      assert {:ok, {:ok, "hello", _}} = collect(port, resolve: pin_to(port, calls))
      assert Agent.get(calls, & &1) == 1
      assert_received {:request, request}
      assert request =~ "host: #{@host}"
      assert request =~ "accept-encoding: identity"
    end
  end

  describe "redirects" do
    test "a redirect to 127.0.0.1 is refused and never dialed" do
      port =
        server([
          "HTTP/1.1 302 Found\r\nlocation: https://127.0.0.1/x\r\ncontent-length: 0\r\n\r\n"
        ])

      assert {:error, :redirect_refused} = collect(port)
      assert_received {:request, _}
      refute_receive {:request, _}, 200
    end

    test "a redirect to an allowlisted name that resolves private is refused" do
      resolve = fn url ->
        if url =~ "cdn.",
          do: RemoteFetch.resolve(url, getaddrs: fn _, _ -> {:ok, [{192, 168, 1, 9}]} end),
          else: pin_to(0).(url)
      end

      port =
        server([
          "HTTP/1.1 302 Found\r\nlocation: https://cdn.oaiusercontent.com/x\r\ncontent-length: 0\r\n\r\n"
        ])

      fixed = fn url ->
        case resolve.(url) do
          {:ok, t} -> {:ok, %{t | url: String.replace(t.url, ":0/", ":#{port}/")}}
          err -> err
        end
      end

      assert {:error, :redirect_refused} = collect(port, resolve: fixed)
      assert_received {:request, _}
      refute_receive {:request, _}, 200
    end

    test "a redirect to an off-list host is refused" do
      port = server(["HTTP/1.1 301 Moved\r\nlocation: https://evil.example.com/x\r\n\r\n"])
      assert {:error, :redirect_refused} = collect(port)
    end

    test "a redirect to an off-list host is counted, a private one is not" do
      event = [:engram, :attachments, :import_host_refused]
      ref = :telemetry_test.attach_event_handlers(self(), [event])

      port =
        server([
          "HTTP/1.1 302 Found\r\nlocation: https://oaisdmntprnew.blob.core.windows.net/f?sig=x\r\n\r\n"
        ])

      assert {:error, :redirect_refused} = collect(port)
      assert_received {^event, ^ref, %{count: 1}, %{host_kind: :azure_blob}}

      port = server(["HTTP/1.1 302 Found\r\nlocation: https://#{@host}:8443/f\r\n\r\n"])
      assert {:error, :redirect_refused} = collect(port)
      refute_received {^event, ^ref, _, _}
    end

    test "an allowlisted redirect is followed, at most twice" do
      hop = "HTTP/1.1 307 Temporary\r\nlocation: /next\r\ncontent-length: 0\r\n\r\n"
      port = server([hop, hop, ok("done")])
      assert {:ok, {:ok, "done", _}} = collect(port)

      port = server([hop, hop, hop, ok("done")])
      assert {:error, :redirect_refused} = collect(port)
    end
  end

  describe "size, encoding and status" do
    test "a declared length over the cap refuses before the body" do
      port =
        server(["HTTP/1.1 200 OK\r\ncontent-length: 5000\r\n\r\n" <> String.duplicate("a", 100)])

      assert {:error, :too_large} = collect(port)
    end

    test "a chunked body over the cap is aborted at the cap" do
      chunk = String.duplicate("a", 600)
      hex = Integer.to_string(600, 16)

      port =
        server([
          "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n" <>
            "#{hex}\r\n#{chunk}\r\n#{hex}\r\n#{chunk}\r\n0\r\n\r\n"
        ])

      assert {:error, :too_large} = collect(port)
    end

    # Mint reads exactly the declared length; the bytes past it are either
    # never read or refused as a malformed next response. Never stored.
    test "a lying Content-Length never delivers more than it declared" do
      port =
        server(["HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\n" <> String.duplicate("z", 5_000)])

      case collect(port) do
        {:ok, {:ok, body, %{content_length: 10}}} -> assert body == String.duplicate("z", 10)
        {:error, reason} -> assert reason in [:transport_error, :too_large]
      end
    end

    test "a body shorter than its declared length is truncated, not stored" do
      port =
        server([
          fn s ->
            :gen_tcp.send(s, "HTTP/1.1 200 OK\r\ncontent-length: 50\r\n\r\nabc")
            :gen_tcp.close(s)
          end
        ])

      assert {:error, reason} = collect(port)
      assert reason in [:truncated, :transport_error]
    end

    test "a gzip response is refused" do
      port = server([ok("\x1f\x8b\x08", "content-encoding: gzip\r\n")])
      assert {:error, :encoding_refused} = collect(port)
    end

    test "a non-200 answers its status" do
      port = server(["HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n"])
      assert {:error, {:http_status, 403}} = collect(port)
    end

    test "the filename comes from Content-Disposition" do
      port = server([ok("x", "content-disposition: attachment; filename=\"report.pdf\"\r\n")])
      assert {:ok, {:ok, "x", %{filename: "report.pdf"}}} = collect(port)

      port =
        server([
          ok("x", "content-disposition: attachment; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf\r\n")
        ])

      assert {:ok, {:ok, "x", %{filename: "résumé.pdf"}}} = collect(port)
    end
  end

  describe "deadlines" do
    test "a body trickled under the idle timeout ends at the absolute deadline" do
      port =
        server([
          fn s ->
            :gen_tcp.send(s, "HTTP/1.1 200 OK\r\ncontent-length: 900\r\n\r\n")

            for _ <- 1..100 do
              :gen_tcp.send(s, "a")
              Process.sleep(50)
            end
          end
        ])

      {micros, result} =
        :timer.tc(fn -> collect(port, deadline_ms: 400, idle_ms: 1_000) end)

      assert {:error, :timeout} = result
      assert micros < 1_500_000
    end

    test "the deadline is 30 s plus the cap at 1 MB/s, clamped to max_deadline_ms" do
      assert RemoteFetch.deadline_ms(0) == 30_000
      assert RemoteFetch.deadline_ms(500_000_000) == 530_000
      assert RemoteFetch.deadline_ms(100_000_000_000) == RemoteFetch.max_deadline_ms()
    end

    # The job's Oban timeout is `longest_timeout/0`: a pull allowed the whole
    # of it leaves no time to store the file, so the job is killed after the
    # bytes arrived and the next attempt pulls the file again from zero.
    test "the longest pull leaves the import job time to store the file" do
      assert RemoteFetch.deadline_ms(100_000_000_000) + :timer.minutes(5) <=
               Engram.Jobs.longest_timeout()
    end
  end

  test "the URL never appears in an error" do
    port = server(["HTTP/1.1 500 Oops\r\ncontent-length: 0\r\n\r\n"])
    refute inspect(collect(port)) =~ "secret"
  end
end
