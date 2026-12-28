defmodule Engram.Notes.CanvasUndo do
  @moduledoc """
  Undo of the canvas heal (`Engram.Notes.CanvasHeal`, #3136), run by hand:

      bin/engram rpc 'IO.inspect Engram.Notes.CanvasUndo.run(note_id: "<id>")'
      bin/engram rpc 'IO.inspect Engram.Notes.CanvasUndo.run(since: ~U[2027-01-02 10:00:00Z])'

  `since:` (and optionally `until:`) picks the boards of one repair run.
  Dry run unless `dry_run: false`. Turn `canvas_shape_heal` off first.

  It writes the board the stored body held BEFORE the heal back through
  `Notes.upsert_note/4`, so devices get it. It does not rebuild the old broken
  shape. Only the history row the heal linked to is used (`restored_from_id`);
  the board being replaced is kept in history first, so an undo can be undone.

  It restores the old board TEXT, not the old CRDT state. Cards that only the
  state held before the heal are not in that text, so an undo removes them
  (they stay in the kept history copy). A board edited after the heal is
  never touched; there is no force option.

  Outcomes, counted and listed by hashed id:

    * `restored` (`would_restore` on a dry run)
    * `same_as_before`: the board already holds the old contents, so there is
      nothing to write. A second run, and most healed boards.
    * `changed_since`: someone changed the board after the heal. Left alone.
    * `copy_missing`: the linked copy is gone. Left alone.
    * `copy_unreadable`: it does not decrypt, belongs to another note or fails
      its hash. Left alone.
    * `not_restorable`: a save cannot store the old board whole (an id twice).
      Left alone.
    * `not_confirmed`: written, but the board read back is not the old one
      (someone edited it meanwhile). Look at it.
    * `rotation_locked`: the user's encryption key is being rotated. Nothing
      was written; run it again later.
    * `note_gone`, `failed`

  A board whose stored body was empty: if the repair moved its text into the
  maps, the kept copy is the board as it was, so it counts `same_as_before`; if
  it only filled in the missing copy there is no pair and nothing to undo.

  Brakes: 200-row windows, at most `limit:` (500) writes a call, and a stop on
  database pressure (`Engram.Backfill.Throttle.pressure/0`), asked before each
  board. A stopped call returns `next:`; pass it back as `from:`. `note_id:`
  reads that note's rows by index and walks nothing.
  """
  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Backfill.{IdWindows, TenantScan, Throttle}
  alias Engram.Crypto.{HMAC, RotationGate, RotationInProgressError}
  alias Engram.Logger.Metadata
  alias Engram.Notes

  alias Engram.Notes.{
    BodyDrift,
    CanvasCodec,
    CanvasHeal,
    CrdtBridge,
    NoteBody,
    Revision,
    Revisions
  }

  alias Engram.Repo
  alias Engram.Vaults

  require Logger

  @limit 500
  @written [:restored, :would_restore, :not_confirmed]
  @empty_body "boards the repair only filled in a missing copy for are not listed: it did " <>
                "not change them, so there is nothing to undo"

  @spec run(keyword()) :: %{
          dry_run: term(),
          counts: %{optional(atom()) => pos_integer()},
          notes: %{optional(atom()) => [String.t()]},
          stopped: atom(),
          next: {Ecto.UUID.t() | nil, Ecto.UUID.t()} | nil,
          note: String.t()
        }
  def run(opts) do
    unless opts[:note_id] || opts[:since],
      do: raise(ArgumentError, "pass note_id: or since:")

    dry_run = Keyword.get(opts, :dry_run, true)
    limit = Keyword.get(opts, :limit, @limit)
    acc = %{counts: %{}, notes: %{}, writes: 0, stopped: nil, next: opts[:from]}

    acc =
      if opts[:note_id],
        do: opts |> heals() |> TenantScan.all() |> undo_each(nil, dry_run, limit, acc),
        else: walk(opts, dry_run, limit, acc)

    %{
      dry_run: dry_run,
      counts: acc.counts,
      notes: acc.notes,
      stopped: acc.stopped,
      next: acc.stopped && acc.next,
      note: @empty_body
    }
  end

  defp walk(opts, dry_run, limit, acc) do
    step = fn ids, ctx, acc ->
      # Asked here too: most windows hold no board to undo.
      acc =
        case Throttle.pressure() do
          nil -> ids |> healed(ctx, opts) |> undo_each(ctx.user_id, dry_run, limit, acc)
          reason -> %{acc | stopped: reason}
        end

      if acc.stopped,
        do: {:halt, acc},
        else: {:cont, %{acc | next: {ctx.user_id, List.last(ids)}}}
    end

    {:ok, acc} =
      IdWindows.reduce_all(Revision, acc, step, from: opts[:from], fun_in_tenant: false)

    acc
  end

  # `next` is the last board handled, so a stopped run resumes after it.
  defp undo_each(heals, user_id, dry_run, limit, acc) do
    Enum.reduce_while(heals, acc, fn heal, acc ->
      case Throttle.pressure() do
        nil ->
          acc = count(acc, heal, undo_gated(heal, dry_run), dry_run)
          acc = %{acc | next: {user_id, heal.id}}
          if acc.writes >= limit, do: {:halt, %{acc | stopped: :limit}}, else: {:cont, acc}

        reason ->
          {:halt, %{acc | stopped: reason}}
      end
    end)
  end

  defp count(acc, heal, outcome, dry_run) do
    hashed = HMAC.hash_id(heal.note_id)

    Logger.info(
      "canvas undo #{outcome} note=#{hashed} dry_run=#{dry_run}",
      Metadata.with_category(:info, :sync)
    )

    %{
      acc
      | counts: Map.update(acc.counts, outcome, 1, &(&1 + 1)),
        notes: Map.update(acc.notes, outcome, [hashed], &[hashed | &1]),
        writes: acc.writes + if(outcome in @written, do: 1, else: 0)
    }
  end

  # The rows of `opts` that are the newest "board the heal wrote" of their note.
  defp heals(opts) do
    actor = CanvasHeal.result_actor()

    query =
      from(r in Revision,
        as: :heal,
        where: r.actor == ^actor,
        order_by: r.id,
        where:
          not exists(
            from(n in Revision,
              where:
                n.note_id == parent_as(:heal).note_id and n.actor == ^actor and
                  n.id > parent_as(:heal).id
            )
          )
      )

    Enum.reduce(opts, query, fn
      {:note_id, id}, q -> where(q, [r], r.note_id == ^id)
      {:since, at}, q -> where(q, [r], r.inserted_at >= ^at)
      {:until, at}, q -> where(q, [r], r.inserted_at <= ^at)
      _, q -> q
    end)
  end

  defp healed(ids, ctx, opts) do
    query = opts |> heals() |> where([r], r.id in ^ids)

    case ctx do
      %{user_id: nil, repo: repo} -> repo.all(query)
      %{user_id: user_id} -> Repo.with_tenant!(user_id, fn -> Repo.all(query) end)
    end
  end

  # As every other write: refused while the user's key is being rotated.
  defp undo_gated(heal, dry_run) do
    RotationGate.gated(fn -> undo(heal, dry_run) end)
  rescue
    RotationInProgressError -> :rotation_locked
  end

  defp undo(%Revision{} = heal, dry_run) do
    with %User{} = user <- Repo.get(User, heal.user_id),
         {:ok, vault} <- Vaults.get_vault(user, heal.vault_id),
         {:ok, note} <- Notes.get_note_by_id(user, vault, heal.note_id),
         {:ok, {before, board}} <- copies(user, heal) do
      cond do
        same_board?(note.content, before) -> :same_as_before
        not same_board?(note.content, board) -> :changed_since
        not restorable?(before) -> :not_restorable
        dry_run -> :would_restore
        true -> restore(user, vault, note, before)
      end
    else
      {:copy, outcome} -> outcome
      {:error, :not_found} -> :note_gone
      nil -> :note_gone
      _ -> :failed
    end
  end

  defp copies(user, heal) do
    Repo.with_tenant!(user.id, fn ->
      case heal.restored_from_id && Repo.get(Revision, heal.restored_from_id) do
        %Revision{note_id: id} = before when id == heal.note_id ->
          with {:ok, old} <- Revisions.read_text(before, user),
               {:ok, board} <- Revisions.read_text(heal, user) do
            {:ok, {old, board}}
          else
            _ -> {:copy, :copy_unreadable}
          end

        %Revision{} ->
          {:copy, :copy_unreadable}

        nil ->
          {:copy, :copy_missing}
      end
    end)
  end

  # Whole document: cards, edges, their order and unknown keys.
  defp same_board?(a, b) do
    case {Engram.Json.decode(a || ""), Engram.Json.decode(b || "")} do
      {{:ok, x}, {:ok, y}} -> x == y
      _ -> a == b
    end
  end

  # The current board goes into history first. `base_hash` makes the write fail
  # if the board moved since it was read.
  defp restore(user, vault, note, before) do
    kept =
      Repo.with_tenant!(user.id, fn ->
        Revisions.keep_text(NoteBody.get(note.id), user, note.content, %{
          actor: "maintenance",
          origin: "edit"
        })
      end)

    with {:ok, _} <- kept,
         {:ok, _} <-
           Notes.upsert_note(
             user,
             vault,
             %{"path" => note.path, "content" => before, "base_hash" => note.content_hash},
             actor: "maintenance"
           ) do
      if restored?(user, vault, note.id, before), do: :restored, else: :not_confirmed
    else
      {:error, :version_conflict, _} -> :changed_since
      _ -> :failed
    end
  end

  # Read back as a device or the API gets it, never taken from the save's reply.
  defp restored?(user, vault, note_id, before) do
    case Notes.get_note_by_id(user, vault, note_id) do
      {:ok, note} -> same_board?(note.content, before)
      _ -> false
    end
  end

  # Whether a save keeps all of `before`: the maps hold one element per id.
  defp restorable?(before) do
    doc = CrdtBridge.new_doc()

    CanvasCodec.seed_into(doc, before) == :ok and
      not BodyDrift.contradicts?(CanvasCodec.project(doc), before)
  end
end
