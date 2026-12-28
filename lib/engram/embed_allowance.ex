defmodule Engram.EmbedAllowance do
  @moduledoc """
  Who pays for an embed: which allowance meters a user, and whether a parked
  note waits on the user's allowance or on ours.

  The rule (decided 2026-12-27): users pay only for what they write or edit;
  re-indexing the system starts is ours, under the daily maintenance ceiling
  (`Engram.Workers.ReconcileEmbeddings`).

  ## Whose park is it

  No column records why a note was parked, but two times tell. A user's own
  write is refused when its pass runs, minutes after the write, and the note
  keeps that `embed_budget_parked_at` for as long as it waits. A park made
  more than a day after the note's last write (`updated_at`) was therefore
  the system's choice of moment: a promotion by the daily sweep, a version
  rebuild, a re-read. Every write moves `updated_at` past the park, so an
  edited note is the user's again at once.

  In doubt the user's allowance pays (a park within the day, a rename since):
  the other way round, a write past the allowance could be embedded free. A
  park from before the time was recorded is the user's too, until its next
  refused pass stamps that pass's time: a day or more after the last write,
  the note is then ours.
  """

  import Ecto.Query, only: [dynamic: 2]

  alias Engram.Billing
  alias Engram.EmbedCeiling
  alias Engram.Notes.Note

  # Longer than any delay between a write and its pass (settle, queue,
  # retries, the 6 h poison cooldown).
  @system_after_seconds 86_400

  @type t :: {:bucket, non_neg_integer()} | {:ceiling, non_neg_integer()} | :unmetered

  @doc """
  What meters `user`'s embeds: Free's refilling bucket, the daily ceiling
  (`Engram.EmbedCeiling`, paid), or nothing (self-host, a -1 override, the
  ceiling switched off). An unusable override reads as 0
  (`Billing.enforced_cap/2`): it can stop embeds, never uncap them.
  """
  @spec of(map()) :: t()
  def of(user) do
    case {Billing.enforced_cap(user, :embed_token_bucket), EmbedCeiling.tokens(user)} do
      {cap, _} when is_integer(cap) -> {:bucket, cap}
      {nil, nil} -> :unmetered
      {nil, ceiling} -> {:ceiling, ceiling}
    end
  end

  @doc "True when the system, not the user's own write, parked the note."
  @spec system_park?(Note.t()) :: boolean()
  def system_park?(%Note{embed_budget_parked_at: %DateTime{} = at, updated_at: %DateTime{} = w}),
    do: DateTime.after?(at, DateTime.add(w, @system_after_seconds, :second))

  def system_park?(%Note{}), do: false

  @doc "`system_park?/1` in SQL, over `notes` as the first binding. Never NULL."
  @spec system_park() :: Ecto.Query.dynamic_expr()
  def system_park do
    dynamic(
      [n],
      coalesce(
        n.embed_budget_parked_at > datetime_add(n.updated_at, ^@system_after_seconds, "second"),
        false
      )
    )
  end
end
