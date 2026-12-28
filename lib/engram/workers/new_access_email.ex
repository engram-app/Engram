defmodule Engram.Workers.NewAccessEmail do
  @moduledoc """
  Tells a user that something new can reach their notes: a device was linked,
  or an API key was created (#855). A connected app has its own email,
  `Engram.Workers.ConnectionCreated`.

  One email per device link or key, never per token refresh. A link is never
  skipped because "a device of that name" is known: whoever links the device
  chooses the name, so that would let them silence the warning.

  A user gets at most `@per_day` of these a day, because all outgoing mail
  shares one pace. Access added beyond that is not silent: it shares one more
  email, sent within about an hour (`"more"`), so at most one an hour.

  The job holds ids only. The name is read when it runs, so a key's name never
  sits in the job table; if the row is gone by then, the email goes out without
  the name. Behind the `new_access_email` flag, default OFF
  (`docs/context/service-flags.md`).
  """

  use Oban.Worker, queue: :events, max_attempts: 10

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts
  alias Engram.Accounts.ApiKey
  alias Engram.Accounts.User
  alias Engram.Auth.DeviceRefreshToken
  alias Engram.Jobs
  alias Engram.Mailer
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias EngramWeb.RateLimiter

  # Emails of their own per user and UTC day; the rest share one (`"more"`).
  @per_day 20
  @day_ms :timer.hours(24)
  @more_delay_s 3600

  @type kind :: :device | :api_key

  @doc "Whether the flag is on."
  @spec sending?() :: boolean()
  def sending?, do: ServiceConfig.get(:new_access_email, false) == true

  @doc """
  Queues the email for `kind`: `id` is the device's token family id, or the API
  key's id. Inside a transaction that owns the `Repo.after_commit/1` queue it
  waits for the commit: a rollback queues nothing, and a failed insert cannot
  undo the access. That failure is logged, never raised.
  """
  @spec announce(Ecto.UUID.t(), kind(), Ecto.UUID.t()) :: :ok
  def announce(user_id, kind, id) when kind in [:device, :api_key],
    do: Repo.after_commit(fn -> enqueue(user_id, kind, id) end)

  defp enqueue(user_id, kind, id) do
    Jobs.never_fail("new_access_announce_failed", fn ->
      if sending?(), do: user_id |> job(kind, id) |> Oban.insert!()
    end)
  end

  defp job(user_id, kind, id) do
    case RateLimiter.hit("new_access_email:#{user_id}", @day_ms, @per_day, :email) do
      {:allow, _} ->
        new(%{user_id: user_id, kind: kind, id: id})

      {:deny, _} ->
        new(%{user_id: user_id, kind: "more"},
          schedule_in: @more_delay_s,
          unique: Jobs.unique({__MODULE__, :more})
        )
    end
  end

  # One send: the pacer's wait plus the HTTP retries.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id} = args} = job) do
    with true <- sending?(),
         %User{deleted_at: nil, email: email} = user when is_binary(email) <-
           Accounts.get_user_uncached(user_id) do
      user |> send_email(args, job) |> Mailer.job_result(job)
    else
      _ -> :ok
    end
  end

  defp send_email(user, %{"kind" => "more"}, job),
    do: Mailer.send_more_access(user, idempotency_key: "new-access-more-#{job.id}")

  defp send_email(user, %{"kind" => kind, "id" => id}, job) do
    Mailer.send_new_access(user, kind, name(kind, user.id, id), at(job),
      idempotency_key: "new-access-#{kind}-#{id}"
    )
  end

  @doc "When the access began: when its job was queued."
  @spec at(Oban.Job.t()) :: DateTime.t()
  def at(%Oban.Job{inserted_at: %DateTime{} = at}), do: at
  def at(%Oban.Job{}), do: DateTime.utc_now()

  defp name("device", user_id, family_id) do
    scoped_one(
      user_id,
      from(t in DeviceRefreshToken,
        where: t.user_id == ^user_id and t.family_id == ^family_id,
        select: t.label,
        limit: 1
      )
    )
  end

  defp name("api_key", user_id, key_id) do
    scoped_one(
      user_id,
      from(k in ApiKey, where: k.user_id == ^user_id and k.id == ^key_id, select: k.name)
    )
  end

  defp scoped_one(user_id, query) do
    {:ok, name} = Repo.with_tenant(user_id, fn -> Repo.one(query) end)
    name
  end
end
