defmodule Engram.PluginRefusals do
  @moduledoc """
  Remembers who is refused for an old plugin, and emails them once when it has
  gone on for three days (#3373). Plugins older than 1.37 retry forever and tell the
  user little or nothing, so only the server can.

  Both refusal seams call `record/2`: `EngramWeb.Plugs.RequirePluginVersion`
  and `EngramWeb.ChannelGate`.

  ## Cost

  The shared rate limiter lets one refusal per user and floor through an hour;
  the rest touch no database. The one let through upserts one row.

  ## When the email goes out

  A refusal at least three days after the first one is the trigger, so a user
  who updated is never mailed: there is no later refusal, and no sweep that
  could guess. The row lock of the upsert makes it once per user and floor
  across nodes, and the job is inserted in the same transaction.

  Raising the floor starts a new row, so a user is also mailed at most once in
  90 days whatever the floor. One still refused when that ends is mailed then.

  ## The flag

  `plugin_update_email` (flags-only, default OFF). Off, a due user is logged
  once as `plugin update email due` with `sending: false` and nothing is sent.
  Turned on, those still refused are mailed at their next recorded refusal;
  those who stopped are not.
  """

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Logger.Metadata
  alias Engram.PluginRefusals.Refusal
  alias Engram.PluginVersion
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Workers.PluginUpdateEmail

  require Logger

  @record_window_ms :timer.hours(1)
  @due_after_s 3 * 24 * 3600
  @email_gap_s 90 * 24 * 3600

  @doc "Whether the email is sent (`plugin_update_email`, default off)."
  @spec sending?() :: boolean()
  def sending?, do: ServiceConfig.get(:plugin_update_email, false) == true

  @doc """
  Records one refusal. `refusal` is the `plugin_upgrade_required` map of
  `Engram.ClientGate`. Always `:ok`: a failure here must not change what the
  refused client is told, so it is logged and the next hour tries again.
  """
  @spec record(User.t() | nil, map(), DateTime.t()) :: :ok
  def record(user, refusal, now \\ DateTime.utc_now())

  # A bare plug call: the pipeline authenticates before the version check.
  def record(nil, _refusal, _now), do: :ok

  def record(%User{id: user_id}, %{min_version: floor} = refusal, now) do
    key = "plugin_refusal:#{user_id}:#{floor}"

    case EngramWeb.RateLimiter.hit(key, @record_window_ms, 1, :plugin_refusal) do
      {:allow, _} ->
        store(user_id, floor, PluginVersion.loggable(refusal.your_version), now)

      {:deny, _} ->
        :ok
    end
  rescue
    e -> failed(Metadata.safe_reason(e))
  catch
    kind, reason -> failed("#{kind}: #{Metadata.safe_exit_reason(reason)}")
  end

  @doc """
  Gives back the claim of an email that was not sent, so it does not count
  toward the 90 days. Never call it after a send was tried: a lost reply may
  hide a delivered email.
  """
  @spec release(Ecto.UUID.t(), String.t()) :: :ok
  def release(user_id, floor) do
    Repo.with_tenant!(user_id, fn ->
      from(r in Refusal, where: r.user_id == ^user_id and r.floor == ^floor)
      |> Repo.update_all(set: [email_queued_at: nil])
    end)

    :ok
  end

  defp failed(reason) do
    Logger.warning(
      "plugin refusal not recorded",
      Metadata.with_category(:warning, :lifecycle, reason: reason)
    )
  end

  defp store(user_id, floor, version, now) do
    now = DateTime.truncate(now, :second)

    Repo.with_tenant!(user_id, fn ->
      row = upsert(user_id, floor, version, now)

      if DateTime.diff(now, row.first_refused_at) >= @due_after_s,
        do: due(row, now, sending?()),
        else: :ok
    end)
  end

  # The conflict arm locks the row, so what comes back is current and stays so
  # until this transaction ends.
  defp upsert(user_id, floor, version, now) do
    Repo.insert!(
      %Refusal{
        user_id: user_id,
        floor: floor,
        plugin_version: version,
        first_refused_at: now,
        last_refused_at: now
      },
      on_conflict: [set: [last_refused_at: now, plugin_version: version]],
      conflict_target: [:user_id, :floor],
      returning: true
    )
  end

  defp due(%Refusal{email_queued_at: %DateTime{}}, _now, _sending?), do: :ok
  defp due(%Refusal{due_at: %DateTime{}}, _now, false), do: :ok

  defp due(row, now, sending?) do
    if emailed_recently?(row.user_id, now), do: :ok, else: claim(row, now, sending?)
  end

  # At most one row per floor the user was ever refused by.
  defp emailed_recently?(user_id, now) do
    since = DateTime.add(now, -@email_gap_s)

    Repo.exists?(from r in Refusal, where: r.user_id == ^user_id and r.email_queued_at > ^since)
  end

  defp claim(row, now, sending?) do
    _ = if sending?, do: PluginUpdateEmail.enqueue!(row.user_id, row.floor)

    {1, _} =
      from(r in Refusal, where: r.id == ^row.id)
      |> Repo.update_all(set: [due_at: row.due_at || now, email_queued_at: if(sending?, do: now)])

    Logger.info(
      "plugin update email due",
      Metadata.with_category(:info, :lifecycle,
        user_id: row.user_id,
        plugin_version: row.plugin_version,
        min_version: row.floor,
        sending: sending?
      )
    )
  end
end
