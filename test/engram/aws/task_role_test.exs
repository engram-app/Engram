defmodule Engram.Aws.TaskRoleTest do
  @moduledoc """
  The ECS task-role endpoint failing under the real `ExAws.Config.AuthCache`.
  Only the socket is stubbed (a Req adapter), so ex_aws, `Engram.Aws.ReqClient`
  and Req's own retry step all run.
  """
  # Mutates OS env, :ex_aws app env and ex_aws's node-wide credential cache.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Engram.Aws.TaskRole
  alias ExAws.Config.AuthCache

  defmodule Endpoint do
    @moduledoc false
    # A Req adapter answering from the test's script (the Agent of this name).
    def run(req) do
      {respond, call, test_pid} =
        Agent.get_and_update(__MODULE__, fn s ->
          {{s.respond, s.calls + 1, s.test_pid}, %{s | calls: s.calls + 1}}
        end)

      send(test_pid, {:request, URI.to_string(req.url), req.options})

      case respond.(call) do
        {:status, status} -> {req, Req.Response.new(status: status, body: "")}
        {:body, body} -> {req, Req.Response.new(status: 200, body: body)}
        {:error, reason} -> {req, %Req.TransportError{reason: reason}}
      end
    end
  end

  @uri_env "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI"

  setup do
    prev_uri = System.get_env(@uri_env)
    prev_metadata = Application.get_env(:ex_aws, :metadata)
    prev_retry = Application.get_env(:engram, :task_role_retry_ms)
    # ex_aws's timers name the process, so they outlive a cache restart. Long
    # enough that none of ours fires during a later test.
    Application.put_env(:engram, :task_role_retry_ms, 600_000)
    System.put_env(@uri_env, "/v2/credentials/test")

    initial = %{respond: fn _n -> {:status, 500} end, calls: 0, test_pid: self()}
    {:ok, script} = Agent.start(fn -> initial end, name: Endpoint)

    # No real sleeping between retries; the shipped delays are asserted below.
    Application.put_env(:ex_aws, :metadata,
      http_opts: [adapter: Endpoint, retry_delay: fn _ -> 0 end]
    )

    reset_cache()

    on_exit(fn ->
      restore_env(:ex_aws, :metadata, prev_metadata)
      restore_env(:engram, :task_role_retry_ms, prev_retry)
      if prev_uri, do: System.put_env(@uri_env, prev_uri), else: System.delete_env(@uri_env)
      reset_cache()
      Agent.stop(script)
    end)

    {:ok, script: script}
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  # An empty cache, as on a fresh node.
  defp reset_cache do
    {:ok, _} = Application.ensure_all_started(:ex_aws)
    :ok = Supervisor.terminate_child(ExAws.Supervisor, AuthCache)
    :persistent_term.erase(TaskRole)
    {:ok, _} = Supervisor.restart_child(ExAws.Supervisor, AuthCache)
  end

  defp respond(script, fun), do: Agent.update(script, &%{&1 | respond: fun, calls: 0})
  defp calls(script), do: Agent.get(script, & &1.calls)

  defp creds(id, expires_in_s) do
    {:body,
     Jason.encode!(%{
       "AccessKeyId" => id,
       "SecretAccessKey" => "secret-" <> id,
       "Token" => "token-" <> id,
       "Expiration" =>
         DateTime.utc_now()
         |> DateTime.add(expires_in_s)
         |> DateTime.truncate(:second)
         |> DateTime.to_iso8601()
     })}
  end

  # What every S3/KMS call does to find its credentials.
  defp key_id do
    chain = Engram.Aws.Credentials.ex_aws_chain(&System.get_env/1)
    ExAws.Config.new(:s3, chain).access_key_id
  end

  describe "first fetch (boot)" do
    test "fails once, then succeeds: the caller gets credentials", %{script: script} do
      respond(script, fn n -> if n == 1, do: {:status, 500}, else: creds("A", 21_600) end)
      pid = Process.whereis(AuthCache)

      capture_log(fn -> assert key_id() == "A" end)

      assert calls(script) == 2
      assert Process.whereis(AuthCache) == pid
    end

    test "every kind of failure is retried", %{script: script} do
      failures = [{:error, :ehostunreach}, {:status, 404}, {:body, ~s({"AccessKeyId":)}]
      respond(script, fn n -> Enum.at(failures, n - 1) || creds("A", 21_600) end)

      capture_log(fn -> assert key_id() == "A" end)
      assert calls(script) == 4
    end

    test "stays down: the call fails after 4 tries and a later call recovers",
         %{script: script} do
      capture_log(fn -> assert {:instance_meta, 4} = {catch_failure(), calls(script)} end)

      respond(script, fn _ -> creds("A", 21_600) end)
      wait_until(fn -> Process.whereis(AuthCache) end)
      assert key_id() == "A"
    end

    test "an already expired answer is a failure, not a set to serve or a busy loop",
         %{script: script} do
      respond(script, fn _ -> creds("A", -60) end)

      capture_log(fn -> assert catch_failure() == :instance_meta end)
      Process.sleep(50)
      assert calls(script) == 4
    end

    test "the shipped limits reach Req and fit ex_aws's 30 s call timeout",
         %{script: script} do
      Application.put_env(
        :ex_aws,
        :metadata,
        http_opts:
          Application.get_env(:ex_aws, :metadata)[:http_opts] |> Keyword.delete(:retry_delay)
      )

      respond(script, fn _ -> creds("A", 21_600) end)
      assert key_id() == "A"
      assert_received {:request, "http://169.254.170.2/v2/credentials/test", opts}

      attempt_ms = opts.connect_options[:timeout] + opts.request_timeout
      backoff_ms = Enum.sum(Enum.map(0..(opts.max_retries - 1), opts.retry_delay))
      assert opts.receive_timeout <= opts.request_timeout
      assert attempt_ms * (opts.max_retries + 1) + backoff_ms < 30_000
      # The ex_aws supervisor gives up on the 4th crash within 5 s. One crash
      # per failed fetch, each at least this long, can never add up to that.
      assert backoff_ms > 5_000
    end
  end

  describe "refresh while the credentials are still valid" do
    # 10 min left is inside the 15 min refresh lead time: a refresh is due.
    test "a long outage keeps them, without a crash or a request per caller",
         %{script: script} do
      respond(script, fn _ -> creds("A", 600) end)
      assert key_id() == "A"
      pid = Process.whereis(AuthCache)

      Application.put_env(:engram, :task_role_retry_ms, 200)
      reset_retry_clock()
      respond(script, fn _ -> {:error, :econnrefused} end)
      started = System.monotonic_time(:millisecond)

      log =
        capture_log(fn ->
          ids =
            for _ <- 1..5, reduce: [] do
              acc ->
                Process.sleep(100)
                acc ++ Task.await_many(for _ <- 1..20, do: Task.async(&key_id/0))
            end

          assert Enum.uniq(ids) == ["A"]
        end)

      assert Process.whereis(AuthCache) == pid
      # One try per 200 ms, for 100 callers. Measured, so a slow runner passes.
      elapsed_ms = System.monotonic_time(:millisecond) - started
      assert calls(script) in 1..(div(elapsed_ms, 200) + 2)
      assert log =~ "aws task-role refresh failed"
      refute log =~ "secret-A"
      refute log =~ "token-A"

      respond(script, fn _ -> creds("B", 21_600) end)
      wait_until(fn -> key_id() == "B" end)
      assert Process.whereis(AuthCache) == pid
      assert calls(script) == 1
    end

    test "a cache restart during the outage does not lose them", %{script: script} do
      respond(script, fn _ -> creds("A", 600) end)
      assert key_id() == "A"
      respond(script, fn _ -> {:status, 500} end)

      :ok = Supervisor.terminate_child(ExAws.Supervisor, AuthCache)
      {:ok, _} = Supervisor.restart_child(ExAws.Supervisor, AuthCache)

      capture_log(fn -> assert key_id() == "A" end)
    end

    test "an already expired or unusable answer never replaces them", %{script: script} do
      respond(script, fn _ -> creds("A", 600) end)
      assert key_id() == "A"

      no_token = ~s({"AccessKeyId":"B","SecretAccessKey":"s","Expiration":"2999-01-01T00:00:00Z"})

      for answer <- [creds("B", -60), {:body, no_token}] do
        respond(script, fn _ -> answer end)
        log = capture_log(fn -> reset_retry_clock() end)

        assert key_id() == "A"
        assert calls(script) == 1
        assert log =~ "aws task-role refresh failed"
      end
    end

    test "expired credentials are never served", %{script: script} do
      respond(script, fn _ -> creds("A", 2) end)
      assert key_id() == "A"
      respond(script, fn _ -> {:status, 500} end)
      Process.sleep(2_100)

      capture_log(fn -> assert catch_failure() == :instance_meta end)
    end
  end

  describe "over a real socket" do
    test "the options work with Req's own HTTP adapter" do
      bypass = Bypass.open()
      {:body, body} = creds("A", 21_600)
      Bypass.expect_once(bypass, "GET", "/creds", &Plug.Conn.resp(&1, 200, body))

      assert {:ok, %{status_code: 200, body: answer}} =
               TaskRole.request("http://localhost:#{bypass.port}/creds", [],
                 follow_redirect: true
               )

      assert Jason.decode!(answer)["AccessKeyId"] == "A"
    end

    test "an endpoint that accepts and never answers is given up on after 2 s" do
      {:ok, socket} = :gen_tcp.listen(0, active: false)
      {:ok, port} = :inet.port(socket)

      {us, result} =
        :timer.tc(fn ->
          TaskRole.request("http://localhost:#{port}/creds", [], max_retries: 0)
        end)

      assert {:error, %{reason: _}} = result
      assert us < 5_000_000
    end
  end

  test "only the task-role endpoint is handled: other URLs keep ex_aws's options",
       %{script: script} do
    respond(script, fn _ -> {:status, 500} end)
    [http_opts: opts] = Application.get_env(:ex_aws, :metadata)
    url = "https://bucket.s3.amazonaws.com/key"

    assert {:ok, %{status_code: 500}} = Engram.Aws.ReqClient.request(:get, url, "", [], opts)
    assert calls(script) == 1
    assert_received {:request, ^url, %{retry: false}}
  end

  test "a static key never asks the endpoint", %{script: script} do
    assert ExAws.Config.new(:s3, access_key_id: "S", secret_access_key: "s").access_key_id == "S"
    assert calls(script) == 0
  end

  # The hold from the first fetch lasts a long interval; drop it so the
  # refresh is due now, as if that interval had passed.
  defp reset_retry_clock do
    if held = :persistent_term.get(TaskRole, nil),
      do: :persistent_term.put(TaskRole, %{held | retry_at: 0})

    send(AuthCache, {:refresh_auth, ExAws.Config.http_config(:s3)})
    :sys.get_state(AuthCache)
  end

  defp catch_failure do
    key_id()
    :no_failure
  catch
    :exit, {{%RuntimeError{message: "Instance Meta Error" <> _}, _stack}, _call} -> :instance_meta
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end
end
