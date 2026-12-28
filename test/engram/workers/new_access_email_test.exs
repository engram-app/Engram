defmodule Engram.Workers.NewAccessEmailTest do
  @moduledoc """
  #855: one email when a device is linked or an API key is created, behind the
  `new_access_email` flag. Swaps the email provider, so not async.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox

  alias Engram.Accounts
  alias Engram.Auth.DeviceFlow
  alias Engram.ServiceConfig
  alias Engram.Workers.NewAccessEmail

  setup :verify_on_exit!

  setup do
    prev =
      for key <- [:email_provider, :frontend_base_url],
          do: {key, Application.get_env(:engram, key)}

    Application.put_env(:engram, :email_provider, Engram.Email.ProviderMock)
    Application.put_env(:engram, :frontend_base_url, "https://app.example.test")

    on_exit(fn ->
      for {key, value} <- prev do
        if is_nil(value),
          do: Application.delete_env(:engram, key),
          else: Application.put_env(:engram, key, value)
      end
    end)

    user = insert(:user, email: "u@example.com", display_name: "Ada")
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp flag_on, do: ServiceConfig.put_override(:new_access_email, true)

  defp link(ctx, label) do
    {:ok, auth} = DeviceFlow.start_device_flow("client_1")
    {:ok, _} = DeviceFlow.authorize_device(auth.user_code, ctx.user, ctx.vault.id, label)
    {:ok, tokens} = DeviceFlow.exchange_device_code(auth.device_code)
    tokens
  end

  defp jobs, do: all_enqueued(worker: NewAccessEmail)

  # Runs the one queued job and returns what was sent.
  defp sent(at \\ ~U[2026-12-28 09:05:00Z]) do
    assert [job] = jobs()
    parent = self()

    expect(Engram.Email.ProviderMock, :send, fn to, subject, html, opts ->
      send(parent, {:sent, %{to: to, subject: subject, html: html, opts: opts}})
      :ok
    end)

    assert :ok = NewAccessEmail.perform(%{job | inserted_at: at})
    assert_received {:sent, sent}
    sent
  end

  test "flag off: linking and creating a key queue nothing", ctx do
    link(ctx, "Laptop")
    {:ok, _, _} = Accounts.create_api_key(ctx.user, "ci")
    assert jobs() == []
  end

  test "flag turned off before the job runs: nothing is sent", ctx do
    flag_on()
    link(ctx, "Laptop")
    ServiceConfig.put_override(:new_access_email, false)
    assert [job] = jobs()
    assert :ok = NewAccessEmail.perform(job)
  end

  test "a linked device: its name, the time, where to remove it", ctx do
    flag_on()
    tokens = link(ctx, "Ada's laptop")
    mail = sent()

    assert mail.to == "u@example.com"
    assert mail.subject == "A new device was linked to your Engram account"

    assert mail.html =~
             "A new device named “Ada&#39;s laptop” was linked to your Engram account on December 28, 2026, 09:05 UTC."

    assert mail.html =~ ~s(href="https://app.example.test/#settings/connections")
    assert mail.opts[:idempotency_key] =~ "new-access-device-"
    refute mail.html =~ tokens.refresh_token
    refute mail.html =~ tokens.access_token
  end

  test "an API key: its name, the time, never the key", ctx do
    flag_on()
    {:ok, raw_key, _} = Accounts.create_api_key(ctx.user, "ci")
    mail = sent()

    assert mail.subject == "A new API key was created in your Engram account"

    assert mail.html =~
             "A new API key named “ci” was created in your Engram account on December 28"

    refute mail.html =~ raw_key
    refute inspect(jobs()) =~ raw_key
  end

  test "the job holds ids, not the name", ctx do
    flag_on()
    link(ctx, "Secret project box")
    assert [%{args: args}] = jobs()
    assert args |> Map.keys() |> Enum.sort() == ["id", "kind", "user_id"]
    refute inspect(args) =~ "Secret"
  end

  test "a second device of the same name is still announced", ctx do
    flag_on()
    link(ctx, "Laptop")
    link(ctx, "Laptop")
    assert length(jobs()) == 2
  end

  test "a token refresh sends nothing", ctx do
    tokens = link(ctx, "Laptop")
    flag_on()
    assert {:ok, _} = DeviceFlow.refresh_access_token(tokens.refresh_token)
    assert jobs() == []
  end

  test "a refused key sends nothing", ctx do
    flag_on()

    assert {:error, :invalid_access} =
             Accounts.create_api_key(ctx.user, "x", {%{Ecto.UUID.generate() => "read"}, "none"})

    assert jobs() == []
  end

  test "a hostile name is text: no markup, no link", ctx do
    flag_on()
    link(ctx, ~s(<a href="https://evil.example">Click</a>))
    mail = sent()
    refute mail.html =~ "<a href=\"https://evil"
    refute mail.html =~ "evil.example"
    assert mail.html =~ "&lt;a href="
    refute mail.subject =~ "Click"
  end

  test "a device with no name", ctx do
    flag_on()
    link(ctx, nil)
    assert sent().html =~ "A new device was linked to your Engram account on December 28, 2026"
  end

  test "a key removed before the email still warns, without the name", ctx do
    flag_on()
    {:ok, _, key} = Accounts.create_api_key(ctx.user, "quick")
    Repo.with_tenant!(ctx.user.id, fn -> Repo.delete!(key) end)
    assert sent().html =~ "A new API key was created in your Engram account on December 28"
  end

  test "another user's key name is never read", ctx do
    flag_on()
    {:ok, _, key} = Accounts.create_api_key(ctx.user, "private name")
    other = insert(:user, email: "o@example.com")
    parent = self()

    expect(Engram.Email.ProviderMock, :send, fn "o@example.com", _, html, _ ->
      send(parent, {:html, html})
      :ok
    end)

    args = %{"user_id" => other.id, "kind" => "api_key", "id" => key.id}
    assert :ok = NewAccessEmail.perform(%Oban.Job{args: args})
    assert_received {:html, html}
    refute html =~ "private name"
  end

  test "a deleted account gets nothing", ctx do
    flag_on()
    link(ctx, "Laptop")
    ctx.user |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update!()
    assert [job] = jobs()
    assert :ok = NewAccessEmail.perform(job)
  end

  describe "many in one day" do
    setup ctx do
      flag_on()
      # A fresh window: the count starts over at midnight UTC.
      EngramWeb.RateLimiter.reset_buckets!(5_000)
      for i <- 1..30, do: {:ok, _, _} = Accounts.create_api_key(ctx.user, "k#{i}")
      {summaries, single} = Enum.split_with(jobs(), &(&1.args["kind"] == "more"))
      %{summaries: summaries, single: single}
    end

    test "one account's emails are capped, the rest share one later email", ctx do
      assert length(ctx.single) == 20
      assert Enum.all?(ctx.single, &(&1.state == "available"))

      assert [%{state: "scheduled", args: args} = summary] = ctx.summaries
      assert args == %{"user_id" => ctx.user.id, "kind" => "more"}
      assert_in_delta DateTime.diff(summary.scheduled_at, DateTime.utc_now()), 3600, 60
    end

    test "the shared email says more was added and where to remove it", ctx do
      assert [summary] = ctx.summaries
      parent = self()

      expect(Engram.Email.ProviderMock, :send, fn "u@example.com", subject, html, opts ->
        send(parent, {:sent, subject, html, opts})
        :ok
      end)

      assert :ok = NewAccessEmail.perform(summary)
      assert_received {:sent, subject, html, opts}
      assert subject == "More devices or API keys were added to your Engram account"
      assert html =~ "More devices or API keys were added to your Engram account."
      assert html =~ ~s(href="https://app.example.test/#settings/connections")
      assert opts[:idempotency_key] == "new-access-more-#{summary.id}"
    end

    # Oban marks it `executing` first; access added from then on needs its own.
    test "access added after the shared email started gets another one", ctx do
      assert [summary] = ctx.summaries
      summary |> Ecto.Changeset.change(state: "executing") |> Repo.update!()
      {:ok, _, _} = Accounts.create_api_key(ctx.user, "later")
      assert [%{args: %{"kind" => "more"}, id: id}] = jobs() -- ctx.single
      assert id != summary.id
    end

    test "another account is still told at once", ctx do
      other = insert(:user, email: "o@example.com")
      {:ok, _, key} = Accounts.create_api_key(other, "first")

      assert [%{args: %{"kind" => "api_key", "id" => id}}] =
               jobs() -- (ctx.single ++ ctx.summaries)

      assert id == key.id
    end
  end

  describe "inside a transaction" do
    test "queued once it commits, not before", ctx do
      flag_on()

      Repo.transaction_after_commit(fn ->
        :ok = NewAccessEmail.announce(ctx.user.id, :device, Ecto.UUID.generate())
        assert jobs() == []
      end)

      assert [_] = jobs()
    end

    test "a rollback queues nothing", ctx do
      flag_on()
      ref = :telemetry_test.attach_event_handlers(self(), [[:oban, :engine, :insert_job, :start]])

      assert {:error, :undone} =
               Repo.transaction_after_commit(fn ->
                 :ok = NewAccessEmail.announce(ctx.user.id, :device, Ecto.UUID.generate())
                 Repo.rollback(:undone)
               end)

      assert jobs() == []
      # Not even tried: a job undone by the database would also leave none.
      refute_received {_, ^ref, _, _}
    end
  end

  describe "the database refuses the job" do
    @describetag capture_log: true

    setup do
      flag_on()

      # Undone with the test's own transaction.
      Repo.query!(
        "ALTER TABLE oban_jobs ADD CONSTRAINT refuse_new_access CHECK (worker <> 'Engram.Workers.NewAccessEmail') NOT VALID"
      )

      :ok
    end

    test "the device is linked and its token works", ctx do
      tokens = link(ctx, "Laptop")
      assert jobs() == []
      assert {:ok, _} = DeviceFlow.refresh_access_token(tokens.refresh_token)
    end

    test "the API key is created", ctx do
      assert {:ok, _, key} = Accounts.create_api_key(ctx.user, "ci")
      assert jobs() == []
      assert Repo.with_tenant!(ctx.user.id, fn -> Repo.reload(key) end)
    end
  end

  @tag capture_log: true
  test "a failure to queue never fails the caller", ctx do
    flag_on()
    assert :ok = NewAccessEmail.announce(ctx.user.id, :device, {:not, :json})
  end
end
