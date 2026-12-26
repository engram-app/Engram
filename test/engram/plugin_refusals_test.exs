defmodule Engram.PluginRefusalsTest do
  # async: false: swaps the email provider and raises the log level.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox

  alias Engram.PluginRefusals
  alias Engram.PluginRefusals.Refusal
  alias Engram.ServiceConfig
  alias Engram.Test.LogCapture
  alias Engram.Workers.PluginUpdateEmail

  setup :verify_on_exit!

  setup do
    level = Logger.level()
    provider = Application.get_env(:engram, :email_provider)
    Logger.configure(level: :info)
    Application.put_env(:engram, :email_provider, Engram.Email.ProviderMock)

    on_exit(fn ->
      Logger.configure(level: level)
      Application.put_env(:engram, :email_provider, provider)
    end)
  end

  @floor "1.43.0"
  @t0 ~U[2026-12-26 08:00:00Z]

  # Every call here is the one the hourly limiter lets through.
  defp refuse(user, after_h, floor \\ @floor, version \\ "1.30.0") do
    reset_limiter(user, floor)

    PluginRefusals.record(
      user,
      %{min_version: floor, your_version: version},
      DateTime.add(@t0, after_h, :hour)
    )
  end

  defp reset_limiter(user, floor) do
    key = "plugin_refusal:#{user.id}:#{floor}"
    EngramWeb.RateLimiter.ETS.set(key, :timer.hours(1), 0)
  end

  defp rows(user), do: Repo.with_tenant!(user.id, fn -> Repo.all(Refusal) end)

  defp due_lines(fun) do
    {_, events} = LogCapture.with_events(fun)
    for %{msg: {:string, "plugin update email due"}, meta: meta} <- events, do: meta
  end

  test "one row per user and floor, from the first refusal to the last" do
    user = insert(:user)
    refuse(user, 0)
    refuse(user, 3, @floor, nil)

    assert [row] = rows(user)
    assert row.first_refused_at == @t0
    assert row.last_refused_at == DateTime.add(@t0, 3, :hour)
    assert row.plugin_version == nil
  end

  test "a retry loop writes once an hour" do
    user = insert(:user)
    refusal = %{min_version: @floor, your_version: "1.30.0"}
    refuse(user, 0)

    for min <- 1..5,
        do: PluginRefusals.record(user, refusal, DateTime.add(@t0, min, :minute))

    assert [%{last_refused_at: @t0}] = rows(user)
  end

  test "a version that is not one is not stored" do
    user = insert(:user)
    refuse(user, 0, @floor, "Secret/plan.md")
    assert [%{plugin_version: nil}] = rows(user)
  end

  test "off by default: a due user is logged once and nothing is queued" do
    user = insert(:user)
    refuse(user, 0)

    assert [] = due_lines(fn -> refuse(user, 23) end)
    assert [meta] = due_lines(fn -> refuse(user, 24) end)
    assert %{user_id: id, sending: false, min_version: @floor, plugin_version: "1.30.0"} = meta
    assert id == user.id
    assert [] = due_lines(fn -> refuse(user, 25) end)

    refute_enqueued(worker: PluginUpdateEmail)
    assert [%{email_queued_at: nil, due_at: %DateTime{}}] = rows(user)
  end

  test "on: queued at the first refusal a day later, once per floor" do
    ServiceConfig.put_override(:plugin_update_email, true)
    user = insert(:user)

    refuse(user, 0)
    refuse(user, 23)
    refute_enqueued(worker: PluginUpdateEmail)

    for h <- [24, 25, 90], do: refuse(user, h)
    assert [_] = all_enqueued(worker: PluginUpdateEmail)

    for h <- [91, 116], do: refuse(user, h, "1.50.0")

    assert ["1.43.0", "1.50.0"] =
             [worker: PluginUpdateEmail]
             |> all_enqueued()
             |> Enum.map(& &1.args["floor"])
             |> Enum.sort()
  end

  test "turned on later, a user who is still refused is mailed" do
    user = insert(:user)
    refuse(user, 0)
    refuse(user, 24)
    refute_enqueued(worker: PluginUpdateEmail)

    ServiceConfig.put_override(:plugin_update_email, true)
    refuse(user, 30)
    assert_enqueued(worker: PluginUpdateEmail, args: %{user_id: user.id, floor: @floor})
  end

  test "a failed write is logged, never raised" do
    # No such user: the foreign key refuses the row.
    ghost = %Engram.Accounts.User{id: Ecto.UUID.generate()}

    {result, events} =
      LogCapture.with_events(fn ->
        PluginRefusals.record(ghost, %{min_version: @floor, your_version: nil}, @t0)
      end)

    assert result == :ok
    assert Enum.any?(events, &(&1.msg == {:string, "plugin refusal not recorded"}))
  end

  describe "PluginUpdateEmail" do
    setup do
      ServiceConfig.put_override(:plugin_update_email, true)
      %{user: insert(:user)}
    end

    defp run(user, floor \\ @floor),
      do: perform_job(PluginUpdateEmail, %{user_id: user.id, floor: floor})

    test "says one device cannot sync and how to update", %{user: user} do
      expect(Engram.Email.ProviderMock, :send, fn to, subject, html, opts ->
        assert to == user.email
        assert subject == "Update your Engram plugin for Obsidian"
        assert html =~ "one of your devices"
        assert html =~ "1.43.0"
        assert html =~ "Check for updates"
        refute html =~ "\u2014"
        assert opts[:idempotency_key] == "plugin-update-#{user.id}-#{@floor}"
        :ok
      end)

      assert :ok = run(user)
    end

    # No expectation on the provider: any send fails these.
    test "sends nothing once the flag is off", %{user: user} do
      ServiceConfig.put_override(:plugin_update_email, false)
      assert :ok = run(user)
    end

    test "sends nothing for a floor no longer in force", %{user: user} do
      assert :ok = run(user, "1.36.0")
    end

    test "sends nothing to a deleted account" do
      assert :ok = run(insert(:user, deleted_at: DateTime.utc_now()))
    end
  end
end
