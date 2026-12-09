defmodule Engram.Workers.LegalNoticeEmail do
  @moduledoc """
  Emails one user about one legal change (`kind` "notice" or "reminder").
  Enqueued only by `Engram.Workers.LegalNoticeDispatch`.

  Skips a deleted user and one who already accepted the version (someone who
  signed up after it was published). A suppressed address is a final skip, a
  provider 429 snoozes without spending an attempt, any other failure is
  returned so Oban retries (`Engram.Mailer.job_result/2`). Legal notices are
  transactional, so analytics opt-out does not apply.

  ## Pacing

  Oban OSS has no rate limiter, so every job gets its own send slot:
  `paced/1` spreads `scheduled_at` at `sends_per_second/0` (the one source of
  truth, `config :engram, Engram.Workers.LegalNoticeEmail`), starting after
  the last slot already handed out. On 2026-12-09 the dispatch inserted 2282
  jobs at once; Resend took 200 and returned 429 for the rest.

  ## Re-sending to the users a version missed

  There is no per-user delivery record, so clearing `notified_at` emails
  everyone again. The undelivered jobs are the record: park them as
  `suspended` with `meta.held = tag` (the Pruner never deletes suspended
  jobs), then `release_held(tag)` re-paces them with their attempts reset.
  """
  # No `unique`: the dispatch inserts with `Oban.insert_all`, which Oban OSS
  # inserts without a uniqueness check. Once-per-user comes from the dispatch's
  # claim on `notified_at` / `reminded_at`; clearing one is how you resend.
  use Oban.Worker, queue: :events, max_attempts: 10

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Accounts.User
  alias Engram.Jobs
  alias Engram.Legal
  alias Engram.Legal.TermsVersion
  alias Engram.Logger.Metadata
  alias Engram.Mailer
  alias Engram.Onboarding
  alias Engram.Repo

  require Logger

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(30)

  @impl Oban.Worker
  def perform(
        %Oban.Job{args: %{"user_id" => id, "document" => doc, "version" => v, "kind" => kind}} =
          job
      ) do
    with %User{deleted_at: nil, email: email} = user when is_binary(email) <-
           Accounts.get_user(id),
         false <- Onboarding.accepted?(user, doc, v),
         %TermsVersion{} = version <- Legal.get(doc, v) do
      user |> Mailer.send_legal_notice(version, kind) |> Mailer.job_result(job)
    else
      _ -> :ok
    end
  end

  @doc "Sends per second across the fleet (`config :engram, #{inspect(__MODULE__)}`)."
  @spec sends_per_second() :: pos_integer()
  def sends_per_second,
    do: :engram |> Application.fetch_env!(__MODULE__) |> Keyword.fetch!(:sends_per_second)

  @doc """
  One job per args map, each `scheduled_at` its own slot at
  `sends_per_second/0`, the first right after the last slot already queued.
  """
  @spec paced([map()]) :: [Ecto.Changeset.t()]
  def paced(args_list) do
    start = next_slot()
    rate = sends_per_second()

    args_list
    |> Enum.with_index()
    |> Enum.map(fn {args, i} ->
      new(args, scheduled_at: DateTime.add(start, div(i * 1000, rate), :millisecond))
    end)
  end

  @doc """
  Re-paces the jobs parked as `suspended` under `meta.held = tag` from the
  next free slot, each with its attempts reset (they were spent on 429s).
  Returns how many were released.
  """
  @spec release_held(String.t()) :: non_neg_integer()
  def release_held(tag), do: Jobs.release_suspended_paced(tag, next_slot(), sends_per_second())

  @doc """
  Logs one warning per document, version and kind counting the jobs
  discarded in the clock hour before `now`'s, so a dropped notice is never
  silent (Oban's own discard line names a job id, not a version). Called
  hourly by `LegalNoticeDispatch`; the discarded rows themselves stay 24 h
  (`Engram.Jobs.retention_seconds/0`), long enough to hold and re-send them.
  An hour with no dispatch run is not reported.
  """
  @spec report_dropped(DateTime.t()) :: :ok
  def report_dropped(%DateTime{} = now) do
    to = %{now | minute: 0, second: 0, microsecond: {0, 6}}
    from = DateTime.add(to, -1, :hour)
    worker = Oban.Worker.to_string(__MODULE__)

    from(j in Oban.Job,
      where: j.state == "discarded" and j.queue == ^queue_name() and j.worker == ^worker,
      where: j.discarded_at >= ^from and j.discarded_at < ^to,
      group_by: [j.args["document"], j.args["version"], j.args["kind"]],
      select: {j.args["document"], j.args["version"], j.args["kind"], count(j.id)}
    )
    |> Repo.all()
    |> Enum.each(fn {document, version, kind, count} ->
      Logger.warning(
        "Legal notice emails dropped: document=#{document} version=#{version} kind=#{kind} count=#{count} discarded between #{DateTime.to_iso8601(from)} and #{DateTime.to_iso8601(to)}",
        Metadata.with_category(:warning, :lifecycle,
          reason_label: :legal_notice_dropped,
          document: document,
          version: version,
          kind: kind,
          count: count
        )
      )
    end)
  end

  # Now, or one slot after the latest job still waiting for its FIRST run. A
  # job that already ran and snoozed (a 429, a quota until next month) holds
  # no slot, or one quota snooze would push every later send back with it.
  defp next_slot do
    now = DateTime.utc_now()
    worker = Oban.Worker.to_string(__MODULE__)

    last =
      from(j in Oban.Job,
        # `queue` so the (state, queue, ...) btree serves it (`Engram.Jobs.unique/2`).
        where: j.queue == ^queue_name() and j.worker == ^worker,
        where: j.state in ["scheduled", "available"],
        where: is_nil(j.attempted_at),
        select: max(j.scheduled_at)
      )
      |> Repo.one()

    case last do
      nil ->
        now

      last ->
        Enum.max([now, DateTime.add(last, div(1000, sends_per_second()), :millisecond)], DateTime)
    end
  end

  # The queue from `use Oban.Worker` above, as oban_jobs stores it.
  defp queue_name, do: __opts__() |> Keyword.fetch!(:queue) |> Atom.to_string()
end
