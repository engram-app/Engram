defmodule EngramWeb.FoldersCreateGateTest do
  @moduledoc """
  #2161: one client sent ~220 single `POST /api/folders` at once. All of them
  were inside the per-minute budget, queued on the vault's row lock and held
  every connection of the web node.
  """
  # async: false: reset_buckets! wipes every rate limit bucket.
  use EngramWeb.ConnCase, async: false

  alias Engram.ConcurrencyGate
  alias Engram.Folders.CreateGate
  alias Engram.ServiceConfig

  setup %{conn: conn} do
    EngramWeb.RateLimiter.reset_buckets!()
    gate = start_supervised!({ConcurrencyGate, limit: 5, per_key: 1, max_waiting: 4})
    use_gate(gate, 50)
    %{conn: conn} |> authed_api_conn() |> Map.new() |> Map.put(:gate, gate)
  end

  defp use_gate(gate, wait),
    do: ServiceConfig.put_override(:folder_create_gate, gate: gate, acquire_timeout: wait)

  # A create of `user` in flight until the holder gets `:go`.
  defp hold(gate, user) do
    test = self()

    pid =
      start_supervised!(
        {Task,
         fn ->
           :ok = ConcurrencyGate.acquire(gate, user.id, 1_000)
           send(test, :held)
           receive do: (:go -> :ok)
         end}
      )

    assert_receive :held, 2_000
    pid
  end

  test "a create over the user's concurrent cap is a 429 that writes and spends nothing",
       %{conn: conn, user: user, vault: vault, gate: gate} do
    prev = Application.fetch_env!(:engram, :folder_create_rate_limit)
    Application.put_env(:engram, :folder_create_rate_limit, limit: 1, period_ms: 60_000)
    on_exit(fn -> Application.put_env(:engram, :folder_create_rate_limit, prev) end)

    holder = hold(gate, user)
    seq = Engram.Vaults.current_seq(user.id, vault.id)

    resp = post(conn, ~p"/api/folders", %{folder: "A"})
    assert %{"error" => "rate_limited"} = json_response(resp, 429)
    assert [secs] = get_resp_header(resp, "retry-after")
    assert String.to_integer(secs) >= 1

    assert conn |> post(~p"/api/folders/batch", %{folders: ["A", "B"]}) |> json_response(429)
    assert Engram.Vaults.current_seq(user.id, vault.id) == seq

    # The refusals left the one-unit budget whole.
    send(holder, :go)
    use_gate(gate, 2_000)
    assert conn |> post(~p"/api/folders/batch", %{folders: ["A", "B"]}) |> json_response(201)
  end

  test "another user is not held up", %{user: user, gate: gate} do
    hold(gate, user)
    %{conn: other} = authed_api_conn(%{conn: build_conn()})
    assert other |> post(~p"/api/folders", %{folder: "A"}) |> json_response(201)
  end

  test "a create waits for a slot and then runs", %{conn: conn, user: user, gate: gate} do
    holder = hold(gate, user)
    use_gate(gate, 5_000)
    Process.send_after(holder, :go, 100)
    assert conn |> post(~p"/api/folders", %{folder: "A"}) |> json_response(201)
  end

  test "every create gives its slot back, a refused one too", %{conn: conn} do
    assert conn |> post(~p"/api/folders", %{folder: "A"}) |> json_response(201)
    assert conn |> post(~p"/api/folders", %{folder: "A"}) |> json_response(201)
    assert conn |> post(~p"/api/folders/batch", %{folders: ["B"]}) |> json_response(201)
  end

  test "MCP create_folder shares the cap", %{user: user, vault: vault, gate: gate} do
    hold(gate, user)

    assert {:error, "rate limited: " <> _} =
             Engram.MCP.Handlers.handle("create_folder", user, vault, %{"folder" => "A"})
  end

  test "a burst never runs more than per_user at once" do
    gate =
      start_supervised!(
        {CreateGate, name: nil, limit: 5, per_user: 2, max_waiting: 64, max_waiting_per_user: 10}
      )

    use_gate(gate, 5_000)
    running = :counters.new(1, [])

    results =
      1..40
      |> Task.async_stream(
        fn _ ->
          CreateGate.run("u", fn ->
            :counters.add(running, 1, 1)
            Process.sleep(20)
            now = :counters.get(running, 1)
            :counters.sub(running, 1, 1)
            now
          end)
        end,
        max_concurrency: 40,
        timeout: 10_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    {ran, refused} = Enum.split_with(results, &is_integer/1)
    assert Enum.max(ran) <= 2
    # 2 running + 10 queued at the least; the rest failed fast.
    assert length(ran) >= 12
    assert Enum.all?(refused, &match?({:error, {:rate_limited, ms}} when ms > 0, &1))
  end
end
