defmodule Engram.Workers.InactivityCleanup do
  @moduledoc """
  Daily Oban cron that runs the §C inactivity ladder:

  - **60 days inactive** → warning #1 email + stamp `inactivity_warning_60_at`.
  - **80 days inactive** → final-notice email + stamp `inactivity_warning_80_at`.
  - **90 days inactive** → soft-delete: drop Qdrant points, set
    `users.deleted_at`. Clerk identity untouched. Only once a final notice
    went out in this idle period and is at least `inactivity_delete_grace_days`
    old (`Engram.ServiceConfig`, default 10, the "about 10 days" the email
    promises). A user past the threshold without one (a lapsed paid plan, an
    `inactivity_delete_days` override below the rungs, a failed send) gets
    the final notice instead and the grace period runs from its stamp
    (#2566). Kill switch: `inactivity_soft_delete` (default on); off skips
    this step and leaves the warnings running.
  - **30 days soft-deleted** → hard-delete: remove user row (cascades to
    notes/vaults/attachments via FK), wipe S3 bucket prefix.

  Paid-tier users (subscription.status in active/past_due/trialing) are
  exempt — they paid for the storage.

  Each rung reads its users a keyset page at a time, oldest first. A warning
  rung stops reading once the run's mail is spent, and each delete rung stops
  deleting at `inactivity_delete_cap_per_run` (`Engram.ServiceConfig`,
  default 1000); the rest wait for the next run.

  All sweeps are idempotent: re-running the cron mid-day re-finds nothing
  because the warning timestamps and `deleted_at` prevent re-firing.

  Mail is bounded (Engram #3117): every send is paced under Resend's 10 a
  second by `Engram.Email.SendRate`, one run mails at most
  `inactivity_email_cap_per_run` (`Engram.ServiceConfig`, default 1,000),
  and a rate-limit 429 is retried after Retry-After. Still limited
  after that, or a quota 429, and the run stops mailing: every user it did not
  reach stays unstamped, so the next daily run picks them up, and nobody is
  hammered into the same limit. Each send carries a Resend Idempotency-Key per
  user, rung and day, so a resend the same day (a node crash between send and
  stamp, an Oban retry, the soft-delete path's final notice after a failed
  80-day send) is not delivered twice. A stamp write that fails is caught per
  user and retried by the next daily run, past Resend's 24 h key window.
  """

  use Oban.Worker, queue: :maintenance, max_attempts: 3

  import Ecto.Query
  import Engram.Pager, only: [keyset_gt: 4]

  alias Engram.Accounts.Lifecycle
  alias Engram.Accounts.User
  alias Engram.Billing
  alias Engram.Logger.Metadata
  alias Engram.Mailer
  alias Engram.Repo
  alias Engram.Repo.Utc
  alias Engram.UsageMeters

  require Logger

  @days_60 60
  @days_80 80
  @days_90 90
  @hard_delete_after_days 30
  # Matches the final notice's "about 10 days until auto-delete".
  @default_grace_days 10

  # Conservative SQL pre-filter for the soft-delete sweep. Per-user
  # `inactivity_delete_days` is then applied in Elixir; this floor just
  # avoids loading every user with a usage_meters row.
  @soft_delete_sql_floor_days 30

  @default_email_cap 1000
  @default_delete_cap 1000
  @page_size 500
  # A rate-limit 429 is retried this many times, waiting Retry-After or a
  # doubling backoff (whichever is longer), each wait capped.
  @rate_limit_retries 3
  @rate_limit_wait_cap_ms 30_000
  # This run's mail budget and deferred count, in the job's own process.
  @mail_key {__MODULE__, :mail}

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Process.put(@mail_key, new_mail_budget())
    # Final notices first: they gate the delete, so a 60-day backlog over the
    # mail cap must not starve them run after run. The soft-delete sweep also
    # sends them (a returning user keeps both old stamps, so neither rung
    # matches them again), so it runs before the 60-day rung too. The rungs
    # are disjoint by last activity, so the order changes nothing else.
    sweep_80_day_warning()
    sweep_soft_delete()
    sweep_60_day_warning()
    sweep_hard_delete()
    log_deferred()
    :ok
  after
    Process.delete(@mail_key)
  end

  defp sweep_60_day_warning do
    sweep_warning(
      @days_60,
      @days_80,
      :warning_60,
      :inactivity_warning_60_at,
      &Mailer.send_inactivity_warning_60/2
    )
  end

  defp sweep_80_day_warning do
    sweep_warning(
      @days_80,
      @days_90,
      :warning_80,
      :inactivity_warning_80_at,
      &Mailer.send_inactivity_warning_80/2
    )
  end

  # Both warning rungs are the same sweep: find live users whose last activity
  # falls inside [floor_days, days) who haven't been stamped yet, mail them,
  # stamp `warned_field`. The floor keeps the rungs disjoint — a user already
  # past the next rung's threshold gets that rung's (sterner) email instead of
  # both.
  defp sweep_warning(days, floor_days, step, warned_field, mailer_fun) do
    cutoff = days_ago(days)
    floor_cutoff = days_ago(floor_days)

    query =
      from(u in User,
        join: m in "usage_meters",
        on: m.user_id == u.id,
        # Already final-noticed this idle period (the soft-delete sweep,
        # which runs first, under a delete override below 80): no
        # milder warning after it.
        where:
          is_nil(u.deleted_at) and
            is_nil(field(u, ^warned_field)) and
            (is_nil(u.inactivity_warning_80_at) or
               u.inactivity_warning_80_at < m.last_active_at) and
            m.last_active_at < ^cutoff and
            m.last_active_at >= ^floor_cutoff,
        # Oldest first: under the mail cap, the users nearest to ageing out
        # of this rung are mailed before newer ones.
        order_by: [asc: m.last_active_at, asc: u.id],
        select: {u, m.last_active_at}
      )

    each_page(
      &after_last_active(query, &1),
      :ok,
      fn {user, _last_active_at}, acc ->
        if warn_enabled?(user),
          do: per_user(user, step, fn -> warn(user, days, warned_field, mailer_fun) end)

        acc
      end,
      fn _ -> mail_open?() end
    )
  end

  # Runs `fun` over the rows of `page_query`, `@page_size` at a time, threading
  # `acc`. Rows are `{user, sort_value}`; `page_query` takes the last row's
  # `{sort_value, user_id}` (nil first). Keyset, not offset: rows leave the set
  # as they are stamped or deleted. `more?` is asked before each further page.
  defp each_page(page_query, acc, fun, more?, cursor \\ nil) do
    size = Application.get_env(:engram, :inactivity_page_size, @page_size)
    rows = Repo.all(limit(page_query.(cursor), ^size), skip_tenant_check: true)
    acc = Enum.reduce(rows, acc, fun)

    if length(rows) == size and more?.(acc) do
      {user, sort_value} = List.last(rows)
      each_page(page_query, acc, fun, more?, {sort_value, user.id})
    else
      acc
    end
  end

  defp after_last_active(query, nil), do: query

  defp after_last_active(query, {last_active_at, id}),
    do: where(query, [u, m], keyset_gt(m.last_active_at, u.id, last_active_at, id))

  defp after_deleted_at(query, nil), do: query

  defp after_deleted_at(query, {deleted_at, id}),
    do: where(query, [u], keyset_gt(u.deleted_at, u.id, deleted_at, id))

  defp mail_open? do
    budget = Process.get(@mail_key) || new_mail_budget()
    not budget.halted and budget.left > 0
  end

  defp delete_cap,
    do: Engram.ServiceConfig.get(:inactivity_delete_cap_per_run, @default_delete_cap)

  # One delete against the run's cap; only a delete that happened spends it.
  defp capped_delete(0, _user, _step, _fun), do: 0

  defp capped_delete(left, user, step, fun) do
    case per_user(user, step, fun) do
      :error -> left
      :ok -> left - 1
    end
  end

  # A failed send is not stamped: the stamp is the proof the notice went out,
  # and the soft delete trusts it (#2566). Returned to `per_user/3`, which
  # counts it, and the next run retries. A suppressed address (bounced or
  # complained) can never be mailed, so it is stamped as sent; otherwise it
  # could never be deleted.
  #
  # A send the run's mail budget does not cover (the per-run cap, or a 429
  # that stopped the run's mail) is `:deferred`: not stamped, not a failure,
  # retried next run like a failed one.
  defp warn(user, days, warned_field, mailer_fun) do
    case send_notice(user, warned_field, mailer_fun) do
      :deferred -> :deferred
      {:error, reason} = error when reason != :suppressed -> error
      _sent -> stamp_warned(user, days, warned_field)
    end
  end

  defp send_notice(user, warned_field, mailer_fun) do
    budget = Process.get(@mail_key) || new_mail_budget()

    if budget.halted or budget.left <= 0 do
      defer(budget)
    else
      Process.put(@mail_key, %{budget | left: budget.left - 1})
      key = idempotency_key(user, warned_field)
      send_with_retry(user, fn -> mailer_fun.(user, idempotency_key: key) end, 0)
    end
  end

  # Resend keeps a key 24 h: one per user, rung and UTC day.
  defp idempotency_key(user, :inactivity_warning_60_at),
    do: "inactivity-warning_60-#{user.id}-#{Date.utc_today()}"

  defp idempotency_key(user, :inactivity_warning_80_at),
    do: "inactivity-warning_80-#{user.id}-#{Date.utc_today()}"

  defp send_with_retry(user, send, attempt) do
    case send.() do
      {:error, {:rate_limited, retry_after}} when attempt < @rate_limit_retries ->
        wait = rate_limit_wait_ms(retry_after, attempt)

        Logger.warning(
          "Inactivity notice rate limited, retrying in #{wait} ms",
          Metadata.with_category(:warning, :lifecycle,
            user_id: user.id,
            reason_label: :email_rate_limited,
            attempt: attempt + 1
          )
        )

        Process.sleep(wait)
        send_with_retry(user, send, attempt + 1)

      {:error, {kind, _}} when kind in [:rate_limited, :quota_exceeded] ->
        budget = Process.get(@mail_key) || new_mail_budget()
        defer(%{budget | halted: true})

      result ->
        result
    end
  end

  defp rate_limit_wait_ms(retry_after, attempt) do
    base = Application.get_env(:engram, :email_retry_base_ms, 1_000)
    hint = if is_integer(retry_after), do: retry_after * 1_000, else: 0

    base
    |> Engram.Jobs.capped_backoff(attempt, @rate_limit_wait_cap_ms)
    |> max(hint)
    |> min(@rate_limit_wait_cap_ms)
  end

  defp defer(budget) do
    Process.put(@mail_key, %{budget | deferred: budget.deferred + 1})
    :deferred
  end

  defp new_mail_budget do
    cap = Engram.ServiceConfig.get(:inactivity_email_cap_per_run, @default_email_cap)
    %{left: cap, halted: false, deferred: 0}
  end

  # One line a run, not one per user: the deferred users are retried tomorrow.
  defp log_deferred do
    case Process.get(@mail_key) do
      %{deferred: n, halted: halted} when n > 0 ->
        Logger.warning(
          "Inactivity sweep deferred at least #{n} notices to the next run",
          Metadata.with_category(:warning, :lifecycle,
            reason_label: :inactivity_mail_deferred,
            deferred: n,
            rate_limited: halted
          )
        )

      _ ->
        :ok
    end
  end

  defp stamp_warned(user, days, warned_field) do
    user
    |> Ecto.Changeset.change(%{warned_field => DateTime.utc_now()})
    |> Repo.update!(skip_tenant_check: true)

    :telemetry.execute(
      [:engram, :abuse, :inactivity_warning],
      %{count: 1, days: days},
      %{user_id: user.id}
    )
  end

  defp sweep_soft_delete do
    if Engram.ServiceConfig.get(:inactivity_soft_delete, true) == true,
      do: sweep_soft_delete_due()
  end

  defp sweep_soft_delete_due do
    floor_cutoff = days_ago(@soft_delete_sql_floor_days)
    now = DateTime.utc_now()

    query =
      from(u in User,
        join: m in "usage_meters",
        on: m.user_id == u.id,
        where: is_nil(u.deleted_at) and m.last_active_at < ^floor_cutoff,
        order_by: [asc: m.last_active_at, asc: u.id],
        select: {u, m.last_active_at}
      )

    each_page(
      &after_last_active(query, &1),
      delete_cap(),
      fn {user, last_active_at}, left ->
        with days when is_integer(days) and days > 0 <- delete_after_days(user),
             cutoff = DateTime.add(now, -days * 86_400, :second),
             true <- compare_lt?(last_active_at, cutoff) do
          soft_delete_once_warned(user, last_active_at, left)
        else
          _ -> left
        end
      end,
      # A spent delete cap still leaves final notices to send, and the reverse.
      fn left -> left > 0 or mail_open?() end
    )
  end

  # Never deletes without a final notice sent in THIS idle period (stamped at
  # or after the last activity: stamps are never cleared when a user comes
  # back) that has aged past the grace period. One missing gets sent now, as
  # the 80-day rung would have, so the grace period runs from its stamp. A
  # user exempt from warnings is never mailed, so never deleted here.
  # Returns the delete cap left.
  defp soft_delete_once_warned(user, last_active_at, left) do
    stamp = user.inactivity_warning_80_at

    cond do
      is_nil(stamp) or compare_lt?(stamp, Utc.to_utc(last_active_at)) ->
        if warn_enabled?(user), do: per_user(user, :warning_80, fn -> final_notice(user) end)
        left

      compare_lt?(stamp, days_ago(grace_days())) ->
        capped_delete(left, user, :soft_delete, fn -> soft_delete(user) end)

      true ->
        left
    end
  end

  defp final_notice(user),
    do: warn(user, @days_80, :inactivity_warning_80_at, &Mailer.send_inactivity_warning_80/2)

  defp grace_days,
    do: Engram.ServiceConfig.get(:inactivity_delete_grace_days, @default_grace_days)

  # Selected through the schemaless "usage_meters" join, so the raw column
  # type decides: NaiveDateTime from `timestamp`, DateTime from `timestamptz`.
  defp compare_lt?(a, %DateTime{} = b), do: DateTime.compare(Utc.to_utc(a), b) == :lt

  defp soft_delete(user) do
    :ok = Lifecycle.soft_delete(user, :inactivity)

    :telemetry.execute(
      [:engram, :abuse, :inactivity_soft_delete],
      %{count: 1},
      %{user_id: user.id}
    )

    Logger.warning(
      "Inactivity soft-delete fired",
      Metadata.with_category(:warning, :lifecycle,
        user_id: user.id,
        reason_label: :inactivity_90d
      )
    )
  end

  defp sweep_hard_delete do
    cutoff = days_ago(@hard_delete_after_days)

    query =
      from(u in User,
        where: not is_nil(u.deleted_at) and u.deleted_at < ^cutoff,
        order_by: [asc: u.deleted_at, asc: u.id],
        select: {u, u.deleted_at}
      )

    each_page(
      &after_deleted_at(query, &1),
      delete_cap(),
      fn {user, _deleted_at}, left ->
        capped_delete(left, user, :hard_delete, fn -> hard_delete(user) end)
      end,
      &(&1 > 0)
    )
  end

  # Every sweep's per-user step runs through here. One user's failure must not
  # abort the rest of the run: the sweeps only re-find users by state, so a
  # raise mid-loop leaves every later user for tomorrow, and a crash that
  # repeats daily (one bad row) starves them forever. Lifecycle itself still
  # raises, so a request-path caller (delete_self, the Clerk webhook) fails
  # loudly and its retry re-runs it.
  #
  # Catches what the step's own process raises, exits or throws (an exit from
  # a GenServer call that timed out, say). It does NOT catch a crash in a
  # process LINKED to this one: that kills the sweep job outright, and only
  # the next daily run picks the rest up.
  #
  # A step that returns `{:error, reason}` is a failure too (a hard delete that
  # rolled back with `:pg_failed`), counted as kind `:error`. The one expected
  # refusal, the last-admin guard, is kind `:refused` at warning level: it
  # recurs daily until ops promotes another admin, so it stays on the counter
  # but must not page (the alert excludes `kind="refused"`).
  #
  # The sweep still returns `:ok`: failing the job would make Oban retry the
  # whole run and resend every warning email. The counter is the signal, on
  # `Engram.PromEx.Reliability` (`..._inactivity_sweep_failed_total`, tags
  # `[:step, :kind]`); its alert is engram-infra#1584.
  defp per_user(user, step, fun) do
    case fun.() do
      {:error, :last_admin} ->
        sweep_failed(user, step, :refused, ":last_admin", :warning)

      {:error, reason} ->
        sweep_failed(user, step, :error, Metadata.safe_reason(reason), :error)

      _ok ->
        :ok
    end
  catch
    kind, reason ->
      sweep_failed(
        user,
        step,
        kind,
        "#{Metadata.safe_reason(reason)} at=#{Metadata.format_location(__STACKTRACE__)}",
        :error
      )
  end

  # `reason` is already redacted: `safe_reason/1` for the value and
  # `format_location/1` (no argument values) for the stacktrace.
  defp sweep_failed(user, step, kind, reason, level) do
    :telemetry.execute(
      [:engram, :abuse, :inactivity_sweep_failed],
      %{count: 1},
      %{user_id: user.id, step: step, kind: kind}
    )

    Logger.log(
      level,
      "Inactivity sweep step failed for one user, continuing",
      Metadata.with_category(level, :lifecycle,
        user_id: user.id,
        step: step,
        kind: kind,
        reason: reason
      )
    )

    :error
  end

  # `{:error, _}` is returned to `per_user/3`, which logs and counts it
  # (`:last_admin` as a `:refused` warning, anything else as an `:error`).
  defp hard_delete(user) do
    with :ok <- Lifecycle.hard_delete(user, :inactivity) do
      :telemetry.execute(
        [:engram, :abuse, :inactivity_hard_delete],
        %{count: 1},
        %{user_id: user.id}
      )

      Logger.warning(
        "Inactivity hard-delete fired",
        Metadata.with_category(:warning, :lifecycle,
          user_id: user.id,
          reason_label: :inactivity_120d
        )
      )
    end
  end

  # Routes through the single source of truth rather than re-deriving it. The
  # key is grant-shaped (`true` == exempt), so enforcement-off (`:unlimited`)
  # means exempt and a self-hosted instance never sends free-tier dunning.
  defp warn_enabled?(user), do: not Billing.inactivity_warnings_exempt?(user)

  defp delete_after_days(user) do
    Billing.effective_limit(user, :inactivity_delete_days)
  end

  defp days_ago(days) do
    DateTime.utc_now() |> DateTime.add(-days * 86_400, :second)
  end

  # Test-only: not used by Oban
  def days_60, do: @days_60
  def days_80, do: @days_80
  def days_90, do: @days_90
  def hard_delete_after_days, do: @hard_delete_after_days

  # Internal-but-exposed for tests that want to drive one sweep at a time
  # without spinning the whole perform/1.
  @doc false
  def __sweep_60__, do: one_sweep(&sweep_60_day_warning/0)
  @doc false
  def __sweep_80__, do: one_sweep(&sweep_80_day_warning/0)
  @doc false
  def __sweep_soft__, do: one_sweep(&sweep_soft_delete/0)
  @doc false
  def __sweep_hard__, do: sweep_hard_delete()
  # `{:error, :pg_failed}` needs a rolled-back purge: only a failed
  # vector-purge enqueue (`Oban.insert` error) rolls it back, and there is no
  # seam to force that, so the classification is driven directly.
  @doc false
  def __per_user__(user, step, fun), do: per_user(user, step, fun)

  # A fresh mail budget per call, as `perform/1` has per run.
  defp one_sweep(sweep) do
    Process.put(@mail_key, new_mail_budget())
    sweep.()
    log_deferred()
  after
    Process.delete(@mail_key)
  end

  # Last_active is on usage_meters; UsageMeters wraps the read.
  @doc false
  def last_active(user_id), do: UsageMeters.last_active_at(user_id)
end
