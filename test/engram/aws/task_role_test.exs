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
  # A static key in the environment wins over the task role, and the CI runner
  # has one. Every test starts without them.
  @key_envs ~w(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
               STORAGE_ACCESS_KEY_ID STORAGE_SECRET_ACCESS_KEY)
  @runtime_envs ~w(STORAGE_BACKEND STORAGE_HOST KEY_PROVIDER AWS_KMS_KEY_ID AWS_REGION)
  @envs [@uri_env | @key_envs ++ @runtime_envs]

  setup do
    prev_env = Map.new(@envs, &{&1, System.get_env(&1)})
    prev_ex_aws = Application.get_all_env(:ex_aws)
    prev_retry = Application.get_env(:engram, :task_role_retry_ms)
    # ex_aws's timers name the process, so they outlive a cache restart. Long
    # enough that none of ours fires during a later test.
    Application.put_env(:engram, :task_role_retry_ms, 600_000)
    Enum.each(@key_envs, &System.delete_env/1)
    System.put_env(@uri_env, "/v2/credentials/test")

    initial = %{respond: fn _n -> {:status, 500} end, calls: 0, test_pid: self()}
    {:ok, script} = Agent.start(fn -> initial end, name: Endpoint)

    # No real sleeping between retries; the shipped delays are asserted below.
    Application.put_env(:ex_aws, :metadata,
      http_opts: [adapter: Endpoint, retry_delay: fn _ -> 0 end]
    )

    reset_cache()

    on_exit(fn ->
      for {key, _} <- Application.get_all_env(:ex_aws), do: Application.delete_env(:ex_aws, key)
      Application.put_all_env(ex_aws: prev_ex_aws)
      restore_env(:engram, :task_role_retry_ms, prev_retry)
      # nil deletes the variable.
      System.put_env(prev_env)
      reset_cache()
      Agent.stop(script)
    end)

    {:ok, script: script}
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  # An empty cache, as on a fresh node. The whole application, so that crashes
  # one test causes do not count towards the next one's 3 restarts per 5 s.
  defp reset_cache do
    capture_log(fn -> Application.stop(:ex_aws) end)
    :persistent_term.erase(TaskRole)
    {:ok, _} = Application.ensure_all_started(:ex_aws)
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

  describe "which credentials config/runtime.exs gives every AWS client" do
    setup %{script: script} do
      respond(script, fn _ -> creds("ROLE", 21_600) end)
      :ok
    end

    for {name, env} <- [
          {"no static key set", %{}},
          {"every static key set but empty",
           %{
             "AWS_ACCESS_KEY_ID" => "",
             "AWS_SECRET_ACCESS_KEY" => "",
             "STORAGE_ACCESS_KEY_ID" => "",
             "STORAGE_SECRET_ACCESS_KEY" => ""
           }},
          {"an empty AWS key id", %{"AWS_ACCESS_KEY_ID" => ""}},
          {"an empty AWS secret", %{"AWS_SECRET_ACCESS_KEY" => ""}},
          {"an empty storage key id", %{"STORAGE_ACCESS_KEY_ID" => ""}},
          {"leftover secrets without a key id",
           %{"AWS_SECRET_ACCESS_KEY" => "old", "STORAGE_SECRET_ACCESS_KEY" => "old"}}
        ] do
      test "the task role: #{name}" do
        load_runtime_config(unquote(Macro.escape(env)))

        for {client, creds} <- clients() do
          assert {client, creds} == {client, {"ROLE", "secret-ROLE", "token-ROLE"}}
        end
      end
    end

    test "static keys still win, without asking the endpoint", %{script: script} do
      load_runtime_config(%{
        "AWS_ACCESS_KEY_ID" => "KMS",
        "AWS_SECRET_ACCESS_KEY" => "kms-secret",
        "STORAGE_ACCESS_KEY_ID" => "STORAGE",
        "STORAGE_SECRET_ACCESS_KEY" => "storage-secret"
      })

      storage = {"STORAGE", "storage-secret", nil}
      kms = {"KMS", "kms-secret", nil}
      assert clients() == [s3: storage, kms: kms, monitoring: storage, appconfig: storage]
      assert calls(script) == 0
    end
  end

  # Evaluates the real runtime.exs as an AWS deployment would and installs its
  # ex_aws part. Prod and dev share that code; :dev needs no prod secrets.
  defp load_runtime_config(key_env) do
    System.put_env(%{
      "STORAGE_BACKEND" => "s3",
      "STORAGE_HOST" => nil,
      "KEY_PROVIDER" => "aws_kms",
      "AWS_KMS_KEY_ID" => "alias/test",
      "AWS_REGION" => "us-east-1"
    })

    System.put_env(key_env)
    config = Config.Reader.read!("config/runtime.exs", env: :dev, target: :host)
    for service <- [:s3, :kms], do: Application.delete_env(:ex_aws, service)
    Application.put_all_env(ex_aws: config[:ex_aws])
  end

  # Every AWS client in the app: S3, KMS, CloudWatch and the AppConfig reader.
  defp clients do
    ex_aws =
      for service <- [:s3, :kms, :monitoring] do
        c = ExAws.Config.new(service)
        {service, {c.access_key_id, c.secret_access_key, c[:security_token]}}
      end

    c = Engram.ServiceConfig.Flags.aws_credentials("us-east-1")
    ex_aws ++ [appconfig: {c[:access_key_id], c[:secret_access_key], c[:token]}]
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
