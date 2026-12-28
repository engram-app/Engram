defmodule Engram.Trash do
  @moduledoc """
  How long deleted content is kept: the one home of the trash window, read by
  every restore, purge and "gone on" date (notes, attachments, vaults).

  The window is `days/0` (28), so deleted content is gone by day 30 with the
  purge jobs' own delay included. It was 30 days, and users who deleted
  something then were told 30. So deletions from before `switch_at/0` keep
  the full 30, whatever the release date turned out to be:

    * `switch_at/0` is stored in the database by the migration that ships
      this module: 7 days after it runs, on each install's own clock. A
      deletion made through an old node during the rollout, or during a
      rollback of up to a week, still falls before it. Not stored (or not
      readable): every deletion keeps 30 days.
    * `expires_at/3` is the rule: before the switch, `deleted_at` + 30 days.
      From the switch on, + 28 days, but never earlier than the last
      30-day deletion (switch + 30 days). So the window tapers from 30 to 28
      days over the two days after the switch and nothing deleted later goes
      earlier.
    * That order makes one `cutoff/3` exact: at any moment, everything
      deleted before it has expired and nothing after it has. A purge takes
      `deleted_at < cutoff`, a restore refuses the same rows.

  Only the standard window changes. An owner with another one (Free's 7 days,
  a per-user override) keeps exactly that many days.
  """

  alias Engram.Maintenance.Cursor

  @days 28
  @days_before 30
  # A file nothing stamped with an undo id (deleted in Obsidian or the web app).
  @plain_attachment_hours 24
  @switch "trash_window_28_days"
  @never ~U[9999-01-01 00:00:00Z]

  @doc "Days deleted content is kept (the standard window)."
  # No `@spec`: a constant body makes pos_integer() a dialyzer
  # `contract_supertype`.
  def days, do: @days

  @doc """
  The moment from which a deletion gets the 28-day window. Read once per
  operation and pass it on: one primary-key read.
  """
  @spec switch_at() :: DateTime.t()
  def switch_at do
    with %{"at" => at} <- Cursor.get(@switch),
         {:ok, at, _offset} <- DateTime.from_iso8601(at) do
      at
    else
      _ -> @never
    end
  end

  @doc "Stores the switch moment (tests)."
  @spec put_switch_at(DateTime.t()) :: :ok
  def put_switch_at(%DateTime{} = at), do: Cursor.put(@switch, %{"at" => DateTime.to_iso8601(at)})

  @doc "When something deleted at `deleted_at` under a `days`-day window is gone."
  @spec expires_at(DateTime.t(), pos_integer(), DateTime.t()) :: DateTime.t()
  def expires_at(deleted_at, days \\ @days, switch_at \\ switch_at())

  def expires_at(deleted_at, @days, switch_at) do
    if DateTime.before?(deleted_at, switch_at),
      do: DateTime.add(deleted_at, @days_before, :day),
      else:
        Enum.max(
          [DateTime.add(deleted_at, @days, :day), DateTime.add(switch_at, @days_before, :day)],
          DateTime
        )
  end

  def expires_at(deleted_at, days, _switch_at), do: DateTime.add(deleted_at, days, :day)

  @doc """
  When a deleted attachment stops being restorable. One an undoable delete
  stamped (`stamped?`: it has a `delete_op_id`) follows `expires_at/3`. Any
  other keeps its stored file only for `plain_attachment_cutoff/1`'s day.
  """
  @spec attachment_expires_at(DateTime.t(), boolean(), pos_integer(), DateTime.t()) ::
          DateTime.t()
  def attachment_expires_at(deleted_at, true, days, switch_at),
    do: expires_at(deleted_at, days, switch_at)

  def attachment_expires_at(deleted_at, false, _days, _switch_at),
    do: DateTime.add(deleted_at, @plain_attachment_hours, :hour)

  @doc "An unstamped attachment deleted before this moment may lose its stored file at `now`."
  @spec plain_attachment_cutoff(DateTime.t()) :: DateTime.t()
  def plain_attachment_cutoff(now), do: DateTime.add(now, -@plain_attachment_hours, :hour)

  @doc """
  When the purge may erase something deleted at `deleted_at` by an owner whose
  restore window is `days`: the later of that window's end and the standard
  one's. The one-row form of `purge_cutoff/3`.
  """
  @spec purge_at(DateTime.t(), pos_integer() | nil, DateTime.t()) :: DateTime.t()
  def purge_at(deleted_at, days, switch_at \\ switch_at()) do
    [days || @days, @days]
    |> Enum.map(&expires_at(deleted_at, &1, switch_at))
    |> Enum.max(DateTime)
  end

  @doc "Everything such an owner deleted before this moment may be erased at `now`."
  @spec purge_cutoff(DateTime.t(), pos_integer() | nil, DateTime.t()) :: DateTime.t()
  def purge_cutoff(now, days, switch_at \\ switch_at()) do
    [days || @days, @days]
    |> Enum.map(&cutoff(now, &1, switch_at))
    |> Enum.min(DateTime)
  end

  @doc """
  Everything deleted before this moment, under a `days`-day window, has
  expired at `now`; nothing deleted from it on has. The set form of
  `expires_at/3`.
  """
  @spec cutoff(DateTime.t(), pos_integer(), DateTime.t()) :: DateTime.t()
  def cutoff(now, days \\ @days, switch_at \\ switch_at())

  def cutoff(now, @days, switch_at) do
    before = DateTime.add(now, -@days_before, :day)
    if DateTime.before?(before, switch_at), do: before, else: DateTime.add(now, -@days, :day)
  end

  def cutoff(now, days, _switch_at), do: DateTime.add(now, -days, :day)
end
