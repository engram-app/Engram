defmodule Engram.Trash.Items do
  @moduledoc """
  What a vault's trash holds, one page at a time: the notes and attachments a
  user deleted that `Engram.Folders.restore_item/4` can still bring back,
  newest first, each with the moment it stops being restorable.

  Two bounded reads (one per table, `limit + 1` rows each) merged on
  `(deleted_at, id)`, so a page costs the same however full the trash is.
  Left out: tombstones a rename or move left behind, notes the purge already
  emptied, and attachments whose stored file is gone or going.

  A row whose name cannot be decrypted is listed with `readable: false` and no
  name, so one damaged row never hides the rest.
  """
  import Ecto.Query

  alias Engram.{Attachments, Billing, Crypto, Notes, Pager, Repo, Trash}
  alias Engram.Notes.{HardDelete, Location}

  require Pager

  @page_default 50

  @type item :: %{
          id: Ecto.UUID.t(),
          kind: :note | :attachment,
          path: String.t() | nil,
          readable: boolean(),
          deleted_at: DateTime.t(),
          expires_at: DateTime.t()
        }

  @doc "Rows per page when the caller asks for none."
  @spec page_default() :: 50
  def page_default, do: @page_default

  @doc """
  One page (`opts`: `Pager.opts/2`), its `next_cursor`, and `retention_days`:
  the days a delete stays restorable on this user's plan, and `emptying`: an
  "Empty trash" is still at work on this vault, `empty_failed`: the last one
  gave up (`Engram.Trash.Erase`).

  `{:error, :invalid_cursor}`, or `Crypto.key_ready/1`'s error: a key that
  will not load is an outage, not a page of damaged rows.
  """
  @spec list(map(), map(), keyword()) ::
          {:ok,
           %{
             items: [item()],
             next_cursor: String.t() | nil,
             retention_days: pos_integer(),
             emptying: boolean(),
             empty_failed: boolean()
           }}
          | {:error, term()}
  def list(user, vault, opts \\ []) do
    limit = Pager.limit(opts[:limit], @page_default)
    scope = Pager.scope(:trash, user, vault)

    user = Crypto.fresh_user(user)

    with {:ok, after_key} <- Pager.decode(scope, opts[:cursor]),
         :ok <- Crypto.key_ready(user) do
      # Before the rows: read after them, a run ending in between would say
      # "finished" beside items it erased.
      emptying = Trash.Erase.emptying?(vault)
      empty_failed = not emptying and Trash.Erase.empty_failed?(vault)
      now = DateTime.utc_now()
      days = Billing.trash_retention_days(user)
      switch_at = Trash.switch_at()
      cutoff = Trash.cutoff(now, days, switch_at)

      [notes, atts] =
        Repo.with_tenant!(user.id, fn ->
          # Unnamed: a generic plan costs an average vault and may walk another
          # trash index past other vaults' rows (`ItemsPlanTest`,
          # docs/context/notes-generic-plan-mis-pick.md).
          for query <- [notes(user, vault, cutoff), attachments(user, vault, cutoff, now)],
              do: Repo.all(page(query, after_key, limit), prepare: :unnamed)
        end)

      {rows, next_cursor} =
        (Enum.map(notes, &{:note, &1}) ++ Enum.map(atts, &{:attachment, &1}))
        |> Enum.sort_by(fn {_kind, row} -> key(row) end, :desc)
        |> Pager.paginate(limit, scope, fn {_kind, row} -> key(row) end)

      paths = paths(rows, user)

      items =
        for {kind, row} <- rows do
          path = paths[row.id]

          %{
            id: row.id,
            kind: kind,
            path: path,
            readable: path != nil,
            deleted_at: row.deleted_at,
            expires_at: expires_at(kind, row, days, switch_at)
          }
        end

      {:ok,
       %{
         items: items,
         next_cursor: next_cursor,
         retention_days: days,
         emptying: emptying,
         empty_failed: empty_failed
       }}
    end
  end

  # Served by `notes_trashed_vault_page` and `attachments_trashed_vault_page`,
  # both `(vault_id, deleted_at, id)`: other vaults' and users' trash is never
  # read. Their predicates are `only_trashed/1`'s (keep them in step).
  defp notes(user, vault, cutoff) do
    from(n in HardDelete.only_trashed(Notes.scoped(user, vault)),
      where: n.deleted_at >= ^cutoff,
      select: struct(n, ^Location.select_fields())
    )
  end

  defp attachments(user, vault, cutoff, now) do
    plain_cutoff = Trash.plain_attachment_cutoff(now)

    from(a in Attachments.only_trashed(Attachments.scoped(user, vault)),
      where: a.deleted_at >= ^cutoff,
      where: not is_nil(a.delete_op_id) or a.deleted_at >= ^plain_cutoff,
      select: struct(a, ^[:delete_op_id | Attachments.tree_fields()])
    )
  end

  defp page(query, after_key, limit) do
    query = from(r in query, order_by: [desc: r.deleted_at, desc: r.id], limit: ^(limit + 1))

    case after_key do
      nil ->
        query

      {micros, id} ->
        at = DateTime.from_unix!(micros, :microsecond)

        from(r in query,
          where:
            Pager.row_gt(
              type(^at, :utc_datetime_usec),
              type(^id, Ecto.UUID),
              r.deleted_at,
              r.id
            )
        )
    end
  end

  # Text order of a lowercase UUID is Postgres's uuid order.
  defp key(row), do: {DateTime.to_unix(row.deleted_at, :microsecond), row.id}

  # `%{id => path}` of the rows that could be read, at the path a restore
  # brings each back to.
  defp paths(rows, user) do
    notes = for {:note, n} <- rows, do: n
    atts = for {:attachment, a} <- rows, do: a

    notes =
      for {{:ok, note}, raw} <- Enum.zip(Crypto.decrypt_notes_batch(notes, user), notes),
          do: {raw.id, note.path}

    atts = for meta <- Attachments.decrypt_tree_rows(atts, user), do: {meta.id, meta.path}
    Map.new(notes ++ atts)
  end

  defp expires_at(:note, row, days, switch_at),
    do: Trash.expires_at(row.deleted_at, days, switch_at)

  defp expires_at(:attachment, row, days, switch_at),
    do: Trash.attachment_expires_at(row.deleted_at, row.delete_op_id != nil, days, switch_at)
end
