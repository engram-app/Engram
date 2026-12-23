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

  alias Engram.Attachments.BlobOwner
  alias Engram.Attachments.RemoteFetch

  @openai "a48cca56-e6da-484e-a814-9c849652bcb3"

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

  # A storage account no other test has cached.
  defp account, do: "acct#{System.unique_integer([:positive])}"

  defp challenge(value),
    do: "HTTP/1.1 401 Unauthorized\r\nwww-authenticate: #{value}\r\ncontent-length: 0\r\n\r\n"

  defp bearer(tenant),
    do:
      challenge(
        "Bearer authorization_uri=https://login.microsoftonline.com/#{tenant}/oauth2/authorize " <>
          "resource_id=https://storage.azure.com"
      )

  # `BlobOwner.check/2` options dialing the local server; the URL asked for is
  # sent to the test as `{:asked, url}`.
  defp azure(port, extra \\ []) do
    test = self()

    [
      resolve: fn url ->
        send(test, {:asked, url})
        uri = URI.parse(url)

        {:ok,
         %{
           url: "http://127.0.0.1:#{port}#{uri.path}?#{uri.query}",
           host: uri.host,
           ip: {127, 0, 0, 1},
           ips: [{127, 0, 0, 1}]
         }}
      end
    ] ++ extra
  end

  describe "the host rule" do
    setup do
      Application.put_env(:engram, :openai_file_hosts, [])
    end

    test "takes real subdomains of oaiusercontent.com and blob accounts, no list needed" do
      for host <- [
            @host,
            "sdmntprnew.oaiusercontent.com",
            "a.b-1.oaiusercontent.com",
            "FILES.OaiUserContent.com",
            "oaisdmntprnew.blob.core.windows.net"
          ] do
        assert :ok = RemoteFetch.validate("https://#{host}/f?sig=1"), host
      end
    end

    test "refuses every look-alike before any lookup" do
      for host <- [
            "oaiusercontent.com",
            "evil-oaiusercontent.com",
            "oaiusercontent.com.evil.com",
            ".oaiusercontent.com",
            "a..oaiusercontent.com",
            "-a.oaiusercontent.com",
            "a_b.oaiusercontent.com",
            "files.oaiusercontent.com.",
            "oaisdmntprx.blob.core.windows.net.evil.com",
            "oaisdmntprx.blob.core.windows.net.",
            "a.oaisdmntprx.blob.core.windows.net",
            "oai-sdmntprx.blob.core.windows.net",
            "ab.blob.core.windows.net",
            String.duplicate("a", 25) <> ".blob.core.windows.net",
            "blob.core.windows.net",
            "oaisdmntprx.file.core.windows.net",
            "169.254.169.254"
          ] do
        url = "https://#{host}/f"
        deny = fn _ -> flunk("looked up #{url}") end

        assert {:error, reason} =
                 RemoteFetch.resolve(url,
                   getaddrs: fn _, _ -> deny.(nil) end,
                   owner: [resolve: deny]
                 )

        assert reason in [:host_not_allowed, :invalid_url, :missing_host], host
      end

      for {url, reason} <- [
            {"https://files.oaiusercontent.com@evil.com/f", :userinfo_present},
            {"https://u:p@files.oaiusercontent.com/f", :userinfo_present},
            {"https://files.oaiusercontent.com:8443/f", :unsupported_port},
            {"http://oaisdmntprx.blob.core.windows.net/f", :not_https}
          ],
          do: assert({:error, ^reason} = RemoteFetch.validate(url))
    end

    test "an extra exact host skips the owner check" do
      account = account()
      host = "#{account}.blob.core.windows.net"
      Application.put_env(:engram, :openai_file_hosts, [host])

      assert {:ok, %{host: ^host}} =
               RemoteFetch.resolve("https://#{host}/f",
                 getaddrs: fn _, _ -> {:ok, [{20, 1, 2, 3}]} end,
                 owner: [resolve: fn _ -> flunk("owner asked") end]
               )
    end

    test "a blob URL resolves only once Azure named OpenAI's tenant; a refusal is reported" do
      event = [:engram, :attachments, :import_host_refused]
      ref = :telemetry_test.attach_event_handlers(self(), [event])

      resolve = fn account, answer ->
        RemoteFetch.resolve("https://#{account}.blob.core.windows.net/SECRET/f.pdf?sig=SECRET",
          getaddrs: fn
            _, :inet -> {:ok, [{20, 1, 2, 3}]}
            _, :inet6 -> {:error, :nxdomain}
          end,
          owner: azure(server([answer]))
        )
      end

      ours = account()
      assert {:ok, %{ip: {20, 1, 2, 3}} = target} = resolve.(ours, bearer(@openai))
      # The file itself is fetched exactly as given.
      assert target.url == "https://20.1.2.3/SECRET/f.pdf?sig=SECRET"
      refute_received {^event, ^ref, _, _}

      # Nothing of the caller's URL but the account reaches Azure's check.
      assert_received {:asked, asked}
      assert asked == "https://#{ours}.blob.core.windows.net/?comp=list"
      assert_received {:request, request}
      assert request =~ ~r"\AGET /\?comp=list HTTP/1\.1\r\n"
      assert request =~ "host: #{ours}.blob.core.windows.net"
      assert request =~ "authorization: Bearer x\r\n"
      assert request =~ "x-ms-version: 2021-08-06"
      refute request =~ "SECRET"

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :owner_refused} =
                   resolve.(account(), bearer("11111111-2222-3333-4444-555555555555"))
        end)

      assert_received {^event, ^ref, %{count: 1}, %{reason: :owner_refused}}
      refute log =~ "SECRET"
    end
  end

  describe "a blob account's owner" do
    test "is OpenAI, somebody else, or unknown: only the first passes" do
      other = "11111111-2222-3333-4444-555555555555"
      login = "https://login.microsoftonline.com"

      for {answer, verdict} <- [
            {bearer(@openai), :ok},
            {bearer(other), {:error, :owner_refused}},
            # No header, or two of them.
            {"HTTP/1.1 401 Unauthorized\r\ncontent-length: 0\r\n\r\n",
             {:error, :owner_unchecked}},
            {String.replace(
               bearer(other),
               "content-length",
               "www-authenticate: Bearer authorization_uri=#{login}/#{@openai}/oauth2/authorize\r\ncontent-length"
             ), {:error, :owner_unchecked}},
            # Not exactly the tenant's URL.
            {bearer("openai.com"), {:error, :owner_unchecked}},
            {challenge("Bearer authorization_uri=https://evil.com/#{@openai}/oauth2/authorize"),
             {:error, :owner_unchecked}},
            {challenge(
               "Bearer authorization_uri=https://login.microsoftonline.com.evil.com/#{@openai}/oauth2/authorize"
             ), {:error, :owner_unchecked}},
            {challenge("Bearer realm=x authorization_uri=#{login}/#{@openai}/oauth2/authorize"),
             {:error, :owner_unchecked}},
            {challenge("Bearer authorization_uri=#{login}/#{@openai}/oauth2/authorizex"),
             {:error, :owner_unchecked}},
            {challenge("Bearer authorization_uri=#{login}/x/#{@openai}/oauth2/authorize"),
             {:error, :owner_unchecked}},
            # The right header on any other status, a redirect included.
            {String.replace(bearer(@openai), "401 Unauthorized", "200 OK"),
             {:error, :owner_unchecked}},
            {String.replace(bearer(@openai), "401 Unauthorized", "302 Found\r\nlocation: /x"),
             {:error, :owner_unchecked}},
            {"not http", {:error, :owner_unchecked}}
          ] do
        assert BlobOwner.check(account(), azure(server([answer]))) == verdict, answer
      end
    end

    test "is unknown when Azure does not answer in time, or has no such name" do
      port = server([fn _socket -> Process.sleep(5_000) end])
      started = System.monotonic_time(:millisecond)
      assert {:error, :owner_unchecked} = BlobOwner.check(account(), azure(port, budget_ms: 150))
      assert System.monotonic_time(:millisecond) - started < 2_000

      assert {:error, :owner_unchecked} =
               BlobOwner.check(account(), resolve: fn _ -> {:error, :dns_failure} end)
    end

    test "is asked once while the answer is cached" do
      for {answer, verdict} <- [
            {bearer(@openai), :ok},
            {bearer("11111111-2222-3333-4444-555555555555"), {:error, :owner_refused}}
          ] do
        account = account()
        opts = azure(server([answer]))
        assert BlobOwner.check(account, opts) == verdict
        assert BlobOwner.check(account, opts) == verdict
        assert_received {:asked, _}
        refute_received {:asked, _}
      end
    end

    test "is asked a bounded number of times per user, a cached one for free" do
      ask = [by: Ecto.UUID.generate(), resolve: fn _ -> {:error, :dns_failure} end]
      ours = account()
      :ok = Engram.Cache.put(:blob_owner, ours, :ok)
      for _ <- 1..BlobOwner.checks_per_hour(), do: BlobOwner.check(account(), ask)

      over = [by: ask[:by], resolve: fn _ -> flunk("asked past the limit") end]
      assert {:error, :owner_unchecked} = BlobOwner.check(account(), over)
      assert :ok = BlobOwner.check(ours, over)
    end

    test "is compared with the configured tenant" do
      prev = Application.get_env(:engram, :openai_azure_tenant_id)
      on_exit(fn -> Application.put_env(:engram, :openai_azure_tenant_id, prev) end)

      Application.put_env(
        :engram,
        :openai_azure_tenant_id,
        "11111111-2222-3333-4444-555555555555"
      )

      assert {:error, :owner_refused} =
               BlobOwner.check(account(), azure(server([bearer(@openai)])))
    end
  end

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

    test "a redirect to an off-list host is counted, another refusal is not" do
      event = [:engram, :attachments, :import_host_refused]
      ref = :telemetry_test.attach_event_handlers(self(), [event])

      port = server(["HTTP/1.1 302 Found\r\nlocation: https://evil.example.com/f?sig=x\r\n\r\n"])
      assert {:error, :redirect_refused} = collect(port)
      assert_received {^event, ^ref, %{count: 1}, %{reason: :host_not_allowed}}

      port = server(["HTTP/1.1 302 Found\r\nlocation: http://#{@host}/f\r\n\r\n"])
      assert {:error, :redirect_refused} = collect(port)
      refute_received {^event, ^ref, _, _}
    end

    test "a redirect to a blob account follows the owner rule" do
      for {reason, expected} <- [
            {:owner_refused, :redirect_refused},
            {:owner_unchecked, :owner_unchecked}
          ] do
        account = account()
        :ok = Engram.Cache.put(:blob_owner_refused, account, {:error, reason})

        port =
          server([
            "HTTP/1.1 302 Found\r\nlocation: https://#{account}.blob.core.windows.net/f\r\n\r\n"
          ])

        assert {:error, ^expected} = collect(port)
        assert_received {:request, _}
        refute_received {:request, _}
      end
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
