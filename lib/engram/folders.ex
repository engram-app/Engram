defmodule Engram.Folders do
  @moduledoc """
  Coordinates folder-level operations that span both notes and attachments.

  Folder rename/delete/move must touch the `notes` AND `attachments` tables.
  `Engram.Notes` cannot depend on `Engram.Attachments` (the latter already
  depends on the former), so this module is the single place that fans a folder
  op out to both. Every *content-mutating* folder surface — folder **rename**,
  **batch-delete**, and **batch-move** (REST + MCP) — routes through here so no
  caller can forget the attachment leg.

  `DELETE /api/folders/:path` picks one of two paths. Without `recursive=true`
  it stays marker-only — `Notes.delete_folder_marker/3` removes just the folder
  marker and deletes no content, so the notes AND attachments under that path
  stay live; with nothing deleted there is nothing to cascade and a coordinator
  hop would be a no-op. That is the shape the Obsidian plugin pushes, because
  Obsidian sends its own per-note deletes alongside the folder delete. With
  `recursive=true` (what the web app sends) it routes through `delete/4` here,
  because a folder with no marker of its own — one the server only derives from
  the paths of the notes inside it — cannot be removed any other way.

  Rename and move are atomic across BOTH tables: each wraps the notes leg and
  the attachment leg in a single `Repo.transaction` (the legs' own
  `Repo.with_tenant` transactions nest as savepoints). Any leg error rolls both
  tables back together, so a conflict can never leave notes moved with
  attachments stranded (Bug 3/6). Their broadcasts are deferred to commit
  (Fix #1): `atomic/1` brackets the outer transaction with
  `Engram.Sync.Broadcast.deferred/1`, so a cascade a later conflict unwinds
  emits nothing.

  Delete is NOT one transaction (#2159). A 7,440-attachment folder held one
  transaction, and the vault seq lock, past the 15 s checkout limit and was
  killed. Delete now scans once outside any transaction, then soft-deletes
  in chunks (`Attachments.delete_chunk_size/0`), each chunk its own short
  transaction: attachments first, then content notes, then folder markers
  last. The contract is idempotent and resumable instead of all-or-nothing:
  a failure leaves the folder visible with what remains under it, and a
  retry rescans and finishes. Each chunk broadcasts once it commits.
  """

  alias Engram.Attachments
  alias Engram.Billing
  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.Folders.CreateGate
  alias Engram.Folders.MarkerStop
  alias Engram.Folders.Rows
  alias Engram.Folders.ToolFolders
  alias Engram.Folders.Wire
  alias Engram.Folders.WriteStop
  alias Engram.Logger.Metadata
  alias Engram.Notes
  alias Engram.Notes.PathSanitizer
  alias Engram.Notes.PathUniques
  alias Engram.Repo
  alias Engram.Sync.Broadcast
  alias Engram.Trash
  alias Engram.Vaults
  alias Engram.Vector.Qdrant
  alias Engram.Workers.RewriteNoteLinks

  require Logger

  @type counts :: %{notes: non_neg_integer(), attachments: non_neg_integer()}

  @op_key :engram_folder_op_fallback

  # `atomic/2` for a rename or batch move, whose index claims were made
  # BEFORE the transaction (a claim cannot join one: see
  # `Notes.with_folder_claims/4`). The notes leg consumes them under the
  # lock, and a failure undoes them.
  defp claimed_atomic(user, vault, claim_fun, fun) do
    Notes.with_folder_claims(user, vault, claim_fun, fn ->
      atomic(vault, fn ->
        with {:ok, result} <- fun.(), :ok <- Notes.folder_claims_consumed(), do: {:ok, result}
      end)
    end)
  end

  # Bug 3 / Bug 6 — atomicity across both tables.
  #
  # Each leg (`Notes.*`, `Attachments.*`) runs its own `Repo.with_tenant`
  # transaction internally. We wrap BOTH legs in a single outer
  # `Repo.transaction` so the inner leg transactions nest as savepoints, and on
  # ANY leg error we `Repo.rollback/1`, unwinding BOTH tables together. Without
  # this, a clean notes leg followed by an attachment-leg conflict left notes
  # moved while attachments stayed put (a permanent split / half-delete).
  #
  # The outer transaction deliberately sets NO tenant context — each leg's own
  # `with_tenant` sets and tears down `app.current_tenant` per call. Because the
  # legs run sequentially (not nested under one another), they don't clobber
  # each other's tenant key.
  # The vault's folder-write lock comes FIRST (`Vaults.lock_folder_writes!/1`,
  # an advisory lock only `FolderTable`'s heal also takes), so no heal commits
  # between the notes leg's scan and its writes: the scan runs inline in this
  # transaction (`Repo.with_tenant_snapshot!/2` cannot raise its isolation).
  # Ordinary writers never take it, so the vault seq lock is still taken at
  # the first write, as before: this adds no hold time on the vault row.
  defp atomic(vault, fun) do
    # Defer cascade broadcasts until AFTER the outer transaction resolves.
    # Each leg's per-item broadcast routes through `Sync.Broadcast.emit/3`,
    # which — because the buffer is active inside `deferred/1` — buffers rather
    # than fires. `deferred/1` then flushes the buffer iff the transaction
    # committed ({:ok, _}) or discards it on rollback ({:error, _}). The buffer
    # brackets the transaction (OUTSIDE the txn) so emits happen INSIDE it via
    # the legs → buffered → flushed post-commit / discarded post-rollback. This
    # closes the phantom-event window where an inner leg's broadcast fired as
    # its savepoint released, before a later attachment conflict rolled the data
    # back, leaving clients with delete/upsert events that never persisted.
    # `transaction_after_commit`: the legs' after_commit work (a delete's room
    # stops) waits for THIS commit, not each leg's nested block.
    # `Rows.with_deferred_retires/1`: a merge's source folder rows are retired
    # after BOTH legs have moved their rows, inside this transaction (#2468).
    Broadcast.deferred(fn ->
      conflict_on_unique(fn ->
        Repo.transaction_after_commit(fn ->
          :ok = Vaults.lock_folder_writes!(vault.id)

          case Rows.with_deferred_retires(fun) do
            {:ok, result} -> result
            {:error, reason} -> Repo.rollback(reason)
          end
        end)
      end)
    end)
  end

  # Read by the schema test that keeps this list to real indexes.
  @doc false
  def path_uniques, do: PathUniques.names()

  # The race backstop (`PathUniques.conflict/2`): the cascade refuses a note
  # collision and merges a marker one before it writes
  # (`Notes.claim_or_consume/4`, `merge_landed_markers!/5`), but a row that
  # lands after those reads still trips a unique index from
  # `BulkRename.update!`.
  defp conflict_on_unique(fun), do: PathUniques.conflict(fun, "folder op")

  @doc """
  The ids of the live folder `root_id` and all its live descendants, for a
  subtree search: a point carries its DIRECT folder's row id, so a subtree is
  the root's id plus every descendant's, expanded at query time (a move or
  rename then changes no payload).

  `{:error, :folder_subtree_too_large}` when the subtree is over
  `Qdrant.max_ids/0`, the size of one `match any` list. The search layer must
  pass it up as a refusal (`Search.input_error_message/1` has its text and
  `SearchController` renders it as 422), never as an empty result: the caller
  narrows the folder. There is no Qdrant-side path-prefix scan to fall back to
  (the path is an encrypted blind index).
  """
  @spec descendant_ids(map(), Ecto.UUID.t(), pos_integer()) ::
          {:ok, [Ecto.UUID.t()]} | {:error, :folder_subtree_too_large | term()}
  def descendant_ids(%{id: vault_id, user_id: user_id}, root_id, cap \\ Qdrant.max_ids()) do
    with {:ok, ids} <-
           Repo.with_tenant(user_id, fn -> Rows.descendant_ids(vault_id, root_id, cap + 1) end) do
      if length(ids) > cap, do: {:error, :folder_subtree_too_large}, else: {:ok, ids}
    end
  end

  @doc """
  Creates explicit folder markers and tells connected devices about the ones
  this call created or undeleted. The one create path for REST single, REST
  batch and MCP `create_folder`.

  Each call spends one unit of the user's `:folder_create_rate_limit` budget
  BEFORE any tenant transaction (#2161): every create can take the vault
  `change_seq` row lock in a pooled transaction, so an unbounded caller drains
  the Ecto pool for all tenants. It lives here, not in a plug, because MCP
  arrives as `POST /api/mcp` and a path-shaped plug cannot see it
  (docs/context/mcp-bypasses-path-shaped-plugs.md). One unit per call, not per
  folder: the cost being bounded is the transaction, and a batch is one.
  A call that can write nothing (empty, all-root, or over the batch cap)
  spends nothing.

  At most a few calls per user run at once (`Engram.Folders.CreateGate`); one
  that finds no slot in time gets the same `:rate_limited` error.

  A re-create of a live folder changes nothing, so it broadcasts nothing; a
  peer would only re-poll `/folders/explicit` for it.

  `rejected` lists every input that was not made, and `reason` says why (the
  one to act on first, when a batch has several; nil when nothing was):
  `:folder_limit` past the plan's `folders_cap`, `:tool_folder` for a
  folder only tools make (`ToolFolders`), `:empty` for the root. Released
  plugins treat `rejected` as final for the pass, so none retries in a loop.
  Undo does not come through here, so it is never refused.

  `origin_device_id:` names the device that asked, for its `folder_changed`
  echo (`Engram.Folders.Wire`).
  """
  @spec create_markers(map(), map(), [String.t()], keyword()) ::
          {:ok, %{folders: [map()], rejected: [String.t()], reason: refusal() | nil}}
          | {:error, {:rate_limited, non_neg_integer()} | term()}
  def create_markers(user, vault, inputs, opts \\ []) when is_list(inputs) do
    # Validate first: a request that can write nothing (empty, all-root, over
    # the batch cap) spends no budget.
    with {:ok, kept, empty} <- Notes.prepare_folder_inputs(inputs),
         {tool, keep} =
           Enum.split_with(kept, fn {_in, name} -> ToolFolders.in_tool_folder?(name) end),
         {:ok, %{folders: entries, over_cap: over_cap}} <-
           create_kept(user, vault, Enum.map(keep, &elem(&1, 0))) do
      broadcast_created(user, vault, entries, opts[:origin_device_id])
      tool = Enum.map(tool, &elem(&1, 0))
      log_refused(user, vault, length(tool), length(over_cap))

      {:ok,
       %{
         folders: entries,
         rejected: empty ++ tool ++ over_cap,
         reason: refusal(over_cap, tool, empty)
       }}
    end
  end

  @typedoc "Why a folder create was refused (`create_markers/4`)."
  @type refusal :: :folder_limit | :tool_folder | :empty

  defp refusal([_ | _], _tool, _empty), do: :folder_limit
  defp refusal(_over_cap, [_ | _], _empty), do: :tool_folder
  defp refusal(_over_cap, _tool, [_ | _]), do: :empty
  defp refusal(_over_cap, _tool, _empty), do: nil

  @doc "What to tell the person whose single folder create was refused."
  @spec refusal_message(refusal()) :: String.t()
  def refusal_message(:folder_limit),
    do:
      "this vault has as many folders as the plan allows; delete some first " <>
        "(folders it already has keep syncing)"

  def refusal_message(:tool_folder),
    do: "folders that developer tools make, such as node_modules, are not stored"

  def refusal_message(:empty), do: "folder must not be empty"

  # Counts, never names: this is how an import like the 2026-12-23 one shows.
  defp log_refused(_user, _vault, 0, 0), do: :ok

  defp log_refused(user, vault, tool, over_cap) do
    Logger.info(
      "folder_create refused tool=#{tool} over_cap=#{over_cap}",
      Metadata.with_category(:info, :sync,
        user_id: HMAC.hash_user_id(to_string(user.id)),
        vault_id: HMAC.hash_id(to_string(vault.id))
      )
    )
  end

  defp create_kept(_user, _vault, []), do: {:ok, %{folders: [], over_cap: []}}

  # The DEK first: a KMS stall holds no gate slot and spends no budget.
  defp create_kept(user, vault, inputs) do
    with {:ok, user} <- Crypto.ensure_dek_loaded(user),
         do: CreateGate.run(user.id, fn -> spend_and_create(user, vault, inputs) end)
  end

  # Budget inside the slot: a call the gate refuses spends nothing, so a burst
  # does not use up the budget its batched retry needs.
  defp spend_and_create(user, vault, inputs) do
    with :ok <- spend_create_budget(user),
         do: Notes.create_folder_markers(user, vault, inputs, cap: cap(user))
  end

  @doc "The most folders a vault of `user` may hold, nil when the plan has no limit."
  @spec cap(map()) :: non_neg_integer() | nil
  def cap(user), do: Billing.enforced_cap(user, :folders_cap)

  defp spend_create_budget(user) do
    opts = Application.fetch_env!(:engram, :folder_create_rate_limit)

    case EngramWeb.RateLimiter.hit(
           "folder_create:#{user.id}",
           Keyword.fetch!(opts, :period_ms),
           Keyword.fetch!(opts, :limit),
           :folder_create
         ) do
      {:allow, _} -> :ok
      {:deny, retry_after_ms} -> {:error, {:rate_limited, retry_after_ms}}
    end
  end

  # `markers` carries each row's id so the web app can patch its tree instead
  # of re-fetching the vault; `folder` is kept for a single create, the shape
  # POST /folders and MCP always sent.
  defp broadcast_created(user, vault, entries, device_id) do
    case for %{created: true, name: n, id: id} <- entries, uniq: true, do: %{id: id, name: n} do
      [] ->
        :ok

      created ->
        names = Enum.map(created, & &1.name)
        payload = %{op: "create", folders: names, markers: created}
        payload = if match?([_], names), do: Map.put(payload, :folder, hd(names)), else: payload
        broadcast_batch(user, vault, payload)
        _ = Wire.changed(user, vault, names, device_id)
        :ok
    end
  end

  @doc """
  Emits `folders.batch` on the vault's sync topic: the one event that tells
  every client to re-read the explicit-folder list (the plugin reads only a
  rename's `from` and `folder`, to remove the emptied old folder; the web app patches its
  tree from a create's `markers`, else re-fetches it). Through `Sync.Broadcast.emit/3`, so inside `atomic/2` or a
  tenant transaction it fires only after commit, and never on rollback.
  `payload` carries `op` plus that op's fields.
  """
  @spec broadcast_batch(map(), map(), map()) :: :ok
  def broadcast_batch(user, vault, payload),
    do: Broadcast.emit("sync:#{user.id}:#{vault.id}", "folders.batch", payload)

  @doc """
  Renames or moves `old_folder` to `new_folder`, notes and attachments in one
  transaction. The notes stay where they are: ONE folder row moves
  (`Engram.Folders.WriteStop`). Since release Q2 the cascade runs only for
  a merge (a live folder already holds `new_folder`); any other op the write
  stop cannot serve is refused `{:error, :folder_unavailable}` before
  anything moves: the install cannot move folders yet (`WriteStop.on?/0`,
  asked only of a move with notes under it, never of a no-op, a folder with no note or a merge), the
  vault holds drift or a note no reader can derive, or notes kept being
  added, moved, renamed or deleted under the folder during the move. Each
  clears on its own, so every client treats it as "try again" (REST 503
  with Retry-After, MCP `folder_unavailable`, the wire's `"failed"`). Either
  logs one `WriteStop.log_op/5` line. The
  counts carry
  `seq:`, the op's seq (`Engram.Folders.Wire.changed/4`; nil only when the
  user's key could not be read for it). `origin_device_id:` names the device
  that asked, for its `folder_changed` echo.

  `{:error, :conflict}`, nothing moved, when a note or attachment would land
  on a path in use, also one that another item of the same move is leaving:
  `a/b` to `a` with `a/b/x.md` and `a/b/b/x.md` (`batch_move/4` too, across
  its folders). Clients cannot be told of two notes trading one path at one
  seq (`Notes.claim_cascade/4`).

  `expect: {folder_id, parent_id}` (the folder-op wire, which names folders
  by id): under the folder lock, before anything moves, the live rows at
  `old_folder` and at `new_folder`'s parent must still be those ids (nil
  parent: the root), else `{:error, :not_found}` and nothing changes. The
  caller resolved the ids to paths before the lock; a move racing in between
  would otherwise move whatever now sits at the old path, or reparent under
  a new row at the parent's old path. One read, O(1). With it, a folder row
  that holds no note and no marker (its last note was deleted) moves too.
  """
  @spec rename(map(), map(), String.t(), String.t(), keyword()) ::
          {:ok,
           %{
             notes: non_neg_integer(),
             attachments: non_neg_integer(),
             folders: non_neg_integer(),
             seq: integer() | nil
           }}
          | {:error, term()}
  def rename(user, vault, old_folder, new_folder, opts \\ []) do
    # Sanitize the target once here: it is the only entry for REST and MCP
    # folder renames, and both legs below would otherwise write it verbatim.
    #
    # The attachment scan + decrypt runs BEFORE the transaction (#2159): held
    # inside it, it was part of what pushed a large rename past the 15 s
    # checkout limit. An attachment added under the folder in between stays
    # at its path, the same outcome as one added just after the rename.
    with {:ok, new_folder} <- PathSanitizer.sanitize_target(new_folder),
         # Never into its own subtree: refused before any scan or write.
         :ok <- refuse_own_subtree(String.trim_trailing(old_folder, "/"), new_folder),
         # The folder reads below raise on a DEK that does not load.
         {:ok, user} <- Crypto.ensure_dek_loaded(user),
         {:ok, att_pairs, att_keyed?} <-
           Attachments.folder_rename_plan(user, vault, old_folder, new_folder) do
      expect = opts[:expect]

      # The cheap refusals run before the claim too, so a refused rename claims
      # nothing; the transaction re-checks them under the lock.
      precheck = fn _pairs ->
        with :ok <- check_expected(user, vault, old_folder, new_folder, expect),
             do: Attachments.check_move_targets(user, vault, att_pairs)
      end

      # Runs at the start of EVERY attempt (`Notes.with_folder_claims/5` calls
      # it again for a stale-claim retry), so an attempt that fails at its
      # claim never leaves the one before it to be logged.
      claim = fn ->
        Process.delete(@op_key)
        Notes.claim_folder_rename(user, vault, old_folder, new_folder, precheck)
      end

      # Read before any claim or transaction (a ledger read, never to be held
      # under the folder-write lock). Only a move that writes one folder row
      # asks.
      ready? = WriteStop.on?()

      # S6 step 6: attachments stay put too, when every one can be found by
      # name: one with no `name_key` (the trigger keys it only while its name
      # and folder reference are current) is read at its stored path, which
      # the move would orphan. So one such row cascades them all.
      att_stop? = att_keyed? and ready?

      Process.delete(@op_key)

      try do
        result =
          claimed_atomic(user, vault, claim, fn ->
            with :ok <- check_expected(user, vault, old_folder, new_folder, expect),
                 {:ok, notes, how} <- notes_leg(user, vault, old_folder, new_folder, ready?),
                 {:ok, folders} <-
                   move_bare_row(user, vault, old_folder, new_folder, notes, how, expect),
                 {:ok, atts} <-
                   attachments_leg(
                     user,
                     vault,
                     {old_folder, new_folder},
                     att_pairs,
                     how,
                     att_stop?
                   ) do
              seq = Wire.changed(user, vault, [new_folder], opts[:origin_device_id])
              if is_nil(seq), do: broadcast_rename_batch(user, vault, old_folder, new_folder)

              {:ok, %{notes: notes, attachments: atts, folders: folders, seq: seq}}
            end
          end)

        finish(user, vault, result)
      after
        # A raising op (or the next one on this process) never sees this
        # op's reason.
        Process.delete(@op_key)
      end
    end
  end

  # The wire sent nothing (`Wire.changed/4` could not read the user's key),
  # so `folders.batch` is the only folder-level signal: without it a device
  # keeps the emptied old folder pinned as explicit. Not sent otherwise:
  # `folder_changed` carries the rename, and a released plugin's re-read runs outside its serial
  # folder-follow lane, so it could pre-create the target and break the
  # one-step on-disk rename. Queued with `Repo.after_commit/1`, after the notes
  # leg's own post-commit broadcasts, so clients get it last (with no outer
  # transaction, which holds for every caller today).
  defp broadcast_rename_batch(user, vault, old_folder, new_folder) do
    Repo.after_commit(fn ->
      broadcast_batch(user, vault, %{
        op: "rename",
        folders: [new_folder],
        folder: new_folder,
        from: old_folder
      })
    end)
  end

  # `{kind, reason}` of the attempt in flight, carried in the process
  # dictionary because a stale claim reruns the whole attempt
  # (`Notes.with_folder_claims/5`): `finish/3` emits ONE line per op, after
  # the retries settle: a merge with whether it committed, a refusal only
  # when the op ended refused (a `raced` first attempt whose re-plan commits
  # logs nothing). An op that ended refused returns `:folder_unavailable`,
  # whatever its last attempt returned (a second `raced` is the claim
  # retry's `:conflict`), so no client reads it as "already exists".
  defp finish(user, vault, result) do
    ok? = match?({:ok, _}, result)

    case Process.delete(@op_key) do
      nil ->
        result

      {:refused, _reason} when ok? ->
        result

      {:refused, reason} ->
        WriteStop.log_op(user, vault, :refused, reason, :error)
        {:error, :folder_unavailable}

      {:cascade, reason} ->
        WriteStop.log_op(user, vault, :cascade, reason, result(ok?))
        result
    end
  end

  defp result(true), do: :ok
  defp result(false), do: :error

  # The write stop (`WriteStop`, release Q2): one folder row, no note row.
  # `:uncascaded` when it moved the row; `:bare` when nothing under the path
  # carried the move (`move_bare_row/7` moves the row, the attachment leg
  # moves the attachments by path, as before). A merge runs the cascade,
  # which merges (`:bare` too: an empty source moves its row alone, the
  # attachments move by path, as before Q2). A branch it cannot serve is a
  # refusal: `:raced` re-plans once (`Notes.with_folder_claims/5`), the rest
  # end the attempt; `finish/3` turns either into `:folder_unavailable`.
  # `ready?` (`WriteStop.on?/0`) is asked only of a move. The attachments
  # follow it (`attachments_leg/5`).
  defp notes_leg(user, vault, old, new, ready?) do
    case Notes.rename_folder_uncascaded(user, vault, old, new, ready?: ready?) do
      {:ok, n} ->
        {:ok, n, :uncascaded}

      {:bare, n} ->
        {:ok, n, :bare}

      {:merge, reason} ->
        Process.put(@op_key, {:cascade, reason})
        with {:ok, n} <- Notes.rename_folder(user, vault, old, new), do: {:ok, n, :bare}

      {:refuse, reason} ->
        Process.put(@op_key, {:refused, reason})
        {:error, if(reason == :raced, do: :claims_stale, else: :folder_unavailable)}

      {:error, _} = err ->
        err
    end
  end

  # S6 step 6: when the notes leg moved only the
  # folder row, the attachments under it stay where they are too, and
  # readers show them under the moved folder by name; the count is the
  # attachments the move carried, none written. Else they move by path.
  # Their embeds are rewritten to the new path all the same (the cascade
  # queued that per attachment, `Attachments.move_pairs/5`): one chain, the
  # old paths recovered from the folder's (`RewriteNoteLinks.folder_move_args/3`).
  #
  # The folder id is read in the tenant's scope: the move's transaction sets
  # none, and unscoped `folders` (FORCE RLS) shows the app role no row, so
  # the chain would carry a nil folder and recover no old path.
  defp attachments_leg(_user, _vault, _folders, [], :uncascaded, true), do: {:ok, 0}

  defp attachments_leg(user, vault, {old, new}, pairs, :uncascaded, true) do
    folder_id =
      Repo.with_tenant!(user.id, fn -> Rows.ids_by_path(user, vault.id, [new])[new] end)

    folder_move = RewriteNoteLinks.folder_move_args(user, folder_id, old)

    :ok =
      Attachments.queue_uncascaded_rewrites(
        user,
        vault,
        Enum.map(pairs, &elem(&1, 0)),
        folder_move
      )

    {:ok, length(pairs)}
  end

  defp attachments_leg(user, vault, _folders, pairs, _how, _stop?),
    do: Attachments.move_folder_pairs(user, vault, pairs)

  defp check_expected(_user, _vault, _old, _new, nil), do: :ok

  defp check_expected(user, vault, old, new, {id, parent_id}) do
    parent = Rows.parent_path(new)
    ids = Repo.with_tenant!(user.id, fn -> Rows.ids_by_path(user, vault.id, [old, parent]) end)

    if ids[old] == id and ids[parent] == parent_id, do: :ok, else: {:error, :not_found}
  end

  # The notes leg moves the folder row only when something under the path is
  # a note or marker. A bare row (a path-made folder whose notes are all gone)
  # still has an id the wire hands out, so the wire moves it here, under the
  # vault seq lock like every folder write. REST and MCP (no `expect:`) move
  # it only when it is EXPLICIT: an empty folder made on purpose, which once
  # markers stop (or after a rollback from that release) has no marker to
  # carry the move (S6 step 4, #2649 review H1); a bare derived row keeps
  # today's 404. `{:ok, folder rows moved}`.
  defp move_bare_row(user, vault, old, new, 0, :bare, {_id, _parent}) do
    Repo.with_tenant!(user.id, fn ->
      _ = Vaults.next_seq!(vault.id)

      with :ok <- Rows.rename(user, vault.id, old, new), do: {:ok, 1}
    end)
  end

  defp move_bare_row(user, vault, old, new, 0, :bare, nil) do
    Repo.with_tenant!(user.id, fn -> Rows.move_bare_explicit(user, vault.id, old, new) end)
  end

  defp move_bare_row(_user, _vault, _old, _new, _notes, _how, _expect), do: {:ok, 0}

  defp refuse_own_subtree(old, new) do
    if old != new and Rows.into_own_subtree?(old, new), do: {:error, :invalid_path}, else: :ok
  end

  @doc """
  Deletes a folder and, when `recursive: true`, everything under it.

  Empty-only by default: if the folder holds any live notes or attachments
  (recursively), returns `{:error, {:not_empty, %{notes: n, attachments: a}}}`
  so an AI caller must explicitly opt into destruction. Nested empty folder
  markers are not content — they are cleared along with the target marker.

  Returns `{:ok, %{notes: n, attachments: a}}` where n/a are the content rows
  removed (0/0 when only a marker was cleared, or the folder did not exist).
  A key that does not load is its own `{:error, reason}`, also when it is lost
  after some of the content was deleted; what is left is still live.

  `op_id:` stamps every row this call deletes with that undo id (#609); see
  `restore_op/3`.
  """
  @spec delete(map(), map(), String.t(), keyword()) ::
          {:ok, counts()} | {:error, {:not_empty, counts()} | term()}
  def delete(user, vault, folder, opts \\ []) do
    recursive = Keyword.get(opts, :recursive, false)
    folder = String.trim_trailing(folder, "/")

    if folder == "" do
      {:error, :root_delete_refused}
    else
      # SCAN ONCE, then decide and delete from that same row set.
      #
      # This closes the TOCTOU gap outright rather than narrowing it. The old
      # shape counted and cascaded through separate full-vault scans: even
      # inside one transaction, READ COMMITTED gives each statement its own
      # snapshot, so a row a concurrent same-user txn committed between them
      # was visible to the delete but not to the count — deleted without
      # `recursive: true` ever having covered it. The guard now decides on
      # EXACTLY the rows `delete_scanned`/`delete_scanned_paths` will remove,
      # so there is no second observation to disagree with the first. It also
      # halves the work: each side previously ran two full fetch+batch-decrypt
      # passes over the vault per delete.
      #
      # Both scans are `with`-chained (not hard-matched) so a crypto fault or a
      # non-ok tenant-unwrap tuple propagates as an error instead of
      # MatchError-ing — and, more importantly, so neither can answer "empty"
      # for "I couldn't tell". The notes leg guards that via `get_dek` plus a
      # reload for a stale user struct; the attachment leg reports how many
      # rows it could not read, which the guard below treats as "unknown"
      # rather than "absent".
      #
      # Reload ONCE here: both scan and apply need a DEK-bearing struct, and
      # each reloads defensively. Doing it up front makes those no-ops.
      user = Crypto.fresh_user(user)
      opts = since_seq(user, vault, opts)

      # No outer transaction (#2159): the scans and the decrypt run outside
      # one, and `delete_scanned/4` commits chunk by chunk.
      with {:ok, note_rows} <- Notes.scan_folders(user, vault, [folder]),
           {:ok, %{paths: att_paths, undecryptable: unreadable}} <-
             Attachments.scan_folder_paths(user, vault, folder) do
        # Markers are not content: an empty folder matches only its own
        # marker row, which must not make it look non-empty.
        notes = Enum.count(note_rows, &(&1.kind == "note"))
        atts = length(att_paths)

        cond do
          notes + atts > 0 and not recursive ->
            {:error, {:not_empty, %{notes: notes, attachments: atts}}}

          # We cannot PROVE this folder is empty. An unreadable row has no
          # decryptable path, so it may or may not live here — and the
          # non-recursive delete exists precisely to refuse when content
          # might be present. `recursive: true` is an explicit "remove
          # whatever is under here", so it proceeds (and logs the orphans
          # below) rather than leaving the user with no way to delete
          # anything at all.
          unreadable > 0 and not recursive ->
            {:error, {:unverifiable, %{undecryptable_attachments: unreadable}}}

          true ->
            log_orphaned_attachments(user, vault, folder, unreadable)

            with {:ok, %{notes: n, attachments: a}} <-
                   delete_scanned(user, vault, [folder], note_rows, att_paths, opts),
                 do: {:ok, %{notes: n, attachments: a}}
        end
      end
    end
  rescue
    e in Crypto.DekUnavailableError -> {:error, e.reason}
  end

  # Markers stopped (S6 step 4): the vault seq before the scan, so the row
  # delete keeps a folder made explicit inside the doomed one meanwhile
  # (`Rows.soft_delete/5`), the job a live marker did. One seq read.
  defp since_seq(user, vault, opts) do
    if MarkerStop.on?(),
      do: Keyword.put(opts, :since_seq, Vaults.current_seq(user.id, vault.id)),
      else: opts
  end

  # Attachments, then content notes, then folder markers: each leg in
  # chunks, each chunk its own transaction (#2159). Markers go last so a
  # failure anywhere leaves the folder in place for a retry to find.
  #
  # `notes` counts content notes; `deleted` every notes row (markers too),
  # both from what was ACTUALLY deleted, not the scan. Since #1346 the
  # membership fence can skip a row that moved in the gap, so the scan count
  # is aspirational.
  defp delete_scanned(user, vault, folders, note_rows, att_paths, opts) do
    op = Keyword.take(opts, [:op_id])
    # A heal conflict on the attachments (`Attachments.settle/3`) stops the
    # delete before any note goes: a retryable `{:error, :conflict}`.
    with {:ok, attachments} <- Attachments.delete_scanned_paths(user, vault, att_paths, op) do
      delete_note_legs(user, vault, folders, note_rows, attachments, op, opts[:since_seq])
    end
  end

  defp delete_note_legs(user, vault, folders, note_rows, attachments, op, since_seq) do
    {content, markers} = Enum.split_with(note_rows, &(&1.kind == "note"))

    %{deleted: d1, notes: n} = delete_note_chunks(user, vault, content, op)
    %{deleted: d2} = delete_note_chunks(user, vault, markers, op)

    # The folder rows go last, like the markers: a failure above leaves the
    # folder in place for a retry to find. Rows only; the notes and
    # attachments were stamped by their own legs.
    _ =
      Repo.with_tenant!(user.id, fn ->
        Rows.soft_delete(user, vault.id, folders, op[:op_id], since_seq)
      end)

    {:ok, %{notes: n, deleted: d1 + d2, attachments: attachments}}
  end

  defp delete_note_chunks(user, vault, rows, op) do
    rows
    |> Enum.chunk_every(Attachments.delete_chunk_size())
    |> Enum.reduce(%{deleted: 0, notes: 0}, fn chunk, acc ->
      {:ok, %{deleted: d, notes: n}} = Notes.delete_scanned(user, vault, chunk, op)
      %{deleted: acc.deleted + d, notes: acc.notes + n}
    end)
  end

  # A recursive/batch delete removes what it can READ. Rows whose path will not
  # decrypt are invisible to both the scan and the delete, so they survive as
  # live rows under a path whose folder marker is gone. That is the safe
  # direction — better an orphan than a silent destruction — but it must not be
  # silent, or the user is told a folder is gone while its storage still bills.
  defp log_orphaned_attachments(_user, _vault, _folder, 0), do: :ok

  defp log_orphaned_attachments(user, vault, folder, count) do
    Logger.warning(
      "folder delete: undecryptable attachments left orphaned",
      Metadata.with_category(:warning, :crypto,
        user_id: user.id,
        vault_id: vault.id,
        folder_depth: length(String.split(folder, "/")),
        orphaned: count
      )
    )

    :ok
  end

  @spec batch_delete(map(), map(), [String.t()], keyword()) ::
          {:ok, counts()} | {:error, term()}
  def batch_delete(user, vault, marker_ids, opts \\ [])

  def batch_delete(_user, _vault, [], _opts), do: {:ok, %{notes: 0, attachments: 0}}

  # Same chunked, resumable cascade as `delete/4` (#2159), `op_id:` included.
  # `notes` here is every notes row removed, markers included (the batch
  # endpoint's contract).
  def batch_delete(user, vault, marker_ids, opts) do
    user = Crypto.fresh_user(user)

    with {:ok, folders} <- Notes.resolve_folder_markers(user, vault, marker_ids),
         user = Crypto.fresh_user(user),
         opts = since_seq(user, vault, opts),
         {:ok, note_rows} <- Notes.scan_folders(user, vault, folders),
         {:ok, att_paths} <- attachment_paths_under(user, vault, folders) do
      with {:ok, %{deleted: notes, attachments: atts}} <-
             delete_scanned(user, vault, folders, note_rows, att_paths, opts),
           do: {:ok, %{notes: notes, attachments: atts}}
    end
  end

  @typedoc "What `restore_op/3` brought back, and what it could not."
  @type restored :: %{
          notes: non_neg_integer(),
          folders: non_neg_integer(),
          attachments: non_neg_integer(),
          skipped: [map()]
        }

  @doc """
  Undoes one undoable delete (#609): brings back every row that the delete
  stamped with `op_id` (`delete/4`, `batch_delete/4`, `Notes.delete_note/4`
  and `Attachments.delete_attachment/4` given `op_id:`), at the paths they
  had. The one restore entry point.

  Plans BOTH tables first and refuses with `{:error, {:limit_reached, key,
  limit, current}}` before restoring anything if the result would pass
  `notes_cap` or `attachment_bytes_cap`, the way `Vaults.restore_vault/2`
  refuses past `vaults_cap`. Then folder markers, notes, attachments, so a
  parent folder is back before its children. A row whose path a live row
  now holds, a row past the owner's trash retention, and an attachment whose
  blob the GC has claimed or reaped, are skipped and listed in `skipped`.

  Idempotent: a restored row leaves the op, so a repeat restores nothing.
  An unknown op id, including another user's, restores nothing too.
  `Crypto.key_ready/1`'s error, with nothing restored, when the key will not load.
  """
  @spec restore_op(map(), map(), String.t()) :: {:ok, restored()} | {:error, term()}
  def restore_op(user, vault, op_id) do
    case Ecto.UUID.cast(op_id) do
      {:ok, op_id} -> do_restore_op(Crypto.fresh_user(user), vault, op_id)
      :error -> {:error, :invalid_op_id}
    end
  end

  @doc """
  Brings back ONE trashed note or attachment by id, however it was deleted
  (the Trash page): `restore_op/3` for a single row, same caps, same skips.
  Its folder comes back with it when that is gone too.

  `{:ok, path}`, `{:error, reason}` with a `restore_op/3` skip reason,
  `{:error, {:limit_reached, ...}}`, `{:error, :not_found}` when no trashed
  item of `kind` has that id in this vault, or `Crypto.key_ready/1`'s error.
  """
  @spec restore_item(map(), map(), :note | :attachment, Ecto.UUID.t()) ::
          {:ok, String.t()} | {:error, term()}
  def restore_item(user, vault, kind, id) do
    user = Crypto.fresh_user(user)
    cutoff = Trash.cutoff(DateTime.utc_now(), Billing.trash_retention_days(user))

    with :ok <- Crypto.key_ready(user) do
      case restore_one(kind, user, vault, {:ids, [id]}, cutoff) do
        {:ok, [path], _skipped} -> {:ok, path}
        {:ok, [], [%{reason: reason} | _]} -> {:error, reason}
        {:ok, [], []} -> {:error, :not_found}
        {:error, _} = err -> err
      end
    end
  end

  defp restore_one(:note, user, vault, which, cutoff) do
    with {:ok, plan} <- Notes.plan_restore(user, vault, which, cutoff),
         {:ok, done} <- Notes.restore_notes(user, vault, which, plan.notes),
         do: {:ok, Enum.map(done.restored, & &1.path), plan.skipped ++ done.skipped}
  end

  defp restore_one(:attachment, user, vault, which, cutoff) do
    with {:ok, plan} <- Attachments.plan_restore(user, vault, which, cutoff),
         {:ok, done} <- Attachments.restore_attachments(user, vault, plan.attachments),
         do: {:ok, done.restored, plan.skipped ++ done.skipped}
  end

  defp do_restore_op(user, vault, op_id) do
    cutoff = Trash.cutoff(DateTime.utc_now(), Billing.trash_retention_days(user))

    with :ok <- Crypto.key_ready(user),
         {:ok, notes} <- Notes.plan_restore(user, vault, op_id, cutoff),
         {:ok, atts} <- Attachments.plan_restore(user, vault, op_id, cutoff),
         # Folder rows before anything that points at them. The plans above
         # refuse without writing, so a refused restore leaves them deleted.
         explicit = restore_rows(user, vault, op_id),
         {:ok, folders} <- restore_markers(user, vault, notes.folders),
         :ok <- broadcast_restored(user, vault, explicit),
         {:ok, n} <- Notes.restore_notes(user, vault, op_id, notes.notes),
         {:ok, a} <- Attachments.restore_attachments(user, vault, atts.attachments) do
      {:ok,
       %{
         notes: length(n.restored),
         # Markers stopped, a revived folder is its row, not a marker.
         folders: folders + length(explicit),
         attachments: length(a.restored),
         skipped: notes.skipped ++ atts.skipped ++ n.skipped ++ a.skipped
       }}
    end
  end

  @doc """
  When a delete made now stops being restorable for `user`
  (`Engram.Trash.expires_at/3` under `Billing.trash_retention_days/1`). What a
  delete reports as `restorable_until`.
  """
  @spec restorable_until(map()) :: DateTime.t()
  def restorable_until(user),
    do: Trash.expires_at(DateTime.utc_now(:second), Billing.trash_retention_days(user))

  # Revives the op's folder rows. Markers stopped (S6 step 4), an empty
  # explicit folder has no marker to re-create, so the explicit rows that came
  # back are returned as created entries for `broadcast_created/4` (peers
  # re-poll `/folders/explicit`). Markers on: none, `restore_markers/3` does it.
  defp restore_rows(user, vault, op_id) do
    # Each page is back at once, so clients hear of it even if a later one fails.
    reread = fn -> broadcast_reread(user, vault) end

    if MarkerStop.on?() do
      # Revived explicit rows and the live rows an explicit one merged into.
      {_n, ids} = Rows.restore_op_explicit(user, vault.id, op_id, reread)
      restored_entries(user, vault, ids)
    else
      _ = Rows.restore_op_explicit(user, vault.id, op_id, reread)
      []
    end
  end

  defp restored_entries(_user, _vault, []), do: []

  defp restored_entries(user, vault, ids) do
    dek = Crypto.dek!(user)
    live = Repo.with_tenant!(user.id, fn -> Rows.paths_by_ids(dek, vault.id, ids) end)
    for {id, name} <- live, do: %{created: true, id: id, name: name}
  end

  # A `folders.batch` that names none has every client re-read the list.
  defp broadcast_reread(user, vault),
    do: broadcast_batch(user, vault, %{op: "create", folders: []})

  # Past one batch, no event per folder.
  defp broadcast_restored(user, vault, entries) do
    if length(entries) > Notes.max_batch_folders(),
      do: broadcast_reread(user, vault),
      else: broadcast_created(user, vault, entries, nil)
  end

  # The marker create path already revives a tombstoned marker in place
  # (and leaves a live one alone), so a restore is a create of the names.
  defp restore_markers(user, vault, names) do
    names
    |> Enum.chunk_every(Notes.max_batch_folders())
    |> Enum.reduce_while({:ok, 0}, fn chunk, {:ok, n} ->
      case Notes.create_folder_markers(user, vault, chunk) do
        {:ok, %{folders: entries}} ->
          broadcast_created(user, vault, entries, nil)
          {:cont, {:ok, n + Enum.count(entries, & &1.created)}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
  end

  @spec batch_move(map(), map(), [String.t()], String.t() | {:path, String.t()}) ::
          {:ok, counts()} | {:error, term()}
  def batch_move(_user, _vault, [], _target), do: {:ok, %{notes: 0, attachments: 0}}

  def batch_move(user, vault, marker_ids, target) do
    # Attachment scan before the transaction (#2159), like `rename/4`; only the
    # moved folders' attachments are read.
    with {:ok, folders} <- Notes.resolve_folder_markers(user, vault, marker_ids),
         {:ok, %{metas: metas}} <- Attachments.scan_under(user, vault, folders),
         # Rows at their shown paths before the transaction (`Attachments.settle/3`).
         :ok <- Attachments.settle(user, vault, Enum.map(metas, & &1.path)) do
      precheck = fn pairs ->
        Attachments.check_move_targets(user, vault, attachment_move_pairs(metas, pairs))
      end

      claim = fn -> Notes.claim_folder_batch_move(user, vault, marker_ids, target, precheck) end

      claimed_atomic(user, vault, claim, fn ->
        with {:ok, %{moved: notes, pairs: pairs}} <-
               Notes.batch_move_folders(user, vault, marker_ids, target),
             {:ok, atts} <- rename_attachments_for(user, vault, metas, pairs) do
          _ = Wire.changed(user, vault, Enum.map(pairs, &elem(&1, 1)), nil)
          {:ok, %{notes: notes, attachments: atts}}
        end
      end)
    end
  end

  # Perf (finding #9): scan the named folders' attachments ONCE per batch op
  # (`Attachments.scan_under/4`: the rows under those folders, not the vault's),
  # then partition the decrypted paths across the N folders — instead of calling
  # `Attachments.delete_folder`/`rename_folder` per folder, each of which ran its
  # own full `list_attachments` scan (O(N × total_attachments) wasted DB work).
  # The pre-filtered paths feed the leaner explicit-list attachment entry points
  # (`delete_scanned_paths/3` for delete; `move_folder_pairs/3` for rename).

  defp attachment_paths_under(_user, _vault, []), do: {:ok, []}

  defp attachment_paths_under(user, vault, folders) do
    # Batch delete is recursive by nature — it removes the named folders and
    # everything under them — so it takes the same reading as `recursive: true`
    # above: delete what is readable, and LOG what is not. Silently returning
    # `attachments: 0` while live rows survive under a deleted marker is the
    # orphaning this whole change exists to stop, and it reached here through
    # the tolerant listing.
    with {:ok, %{metas: metas, unreadable: unreadable}} <-
           Attachments.scan_under(user, vault, folders) do
      log_orphaned_attachments(user, vault, Enum.join(folders, ","), unreadable)
      {:ok, Enum.map(metas, & &1.path)}
    end
  end

  defp rename_attachments_for(_user, _vault, _metas, []), do: {:ok, 0}

  defp rename_attachments_for(user, vault, metas, pairs),
    do: Attachments.move_folder_pairs(user, vault, attachment_move_pairs(metas, pairs))

  defp attachment_move_pairs(metas, pairs) do
    Enum.flat_map(metas, fn %{path: old_path} ->
      case rename_target(old_path, pairs) do
        {:ok, new_path} -> [{old_path, new_path}]
        :no_match -> []
      end
    end)
  end

  # Maps a decrypted attachment path to its new path under whichever {old, new}
  # folder pair owns it. When a batch selects BOTH a parent and a nested child
  # (e.g. `Docs` and `Docs/Sub`), an attachment under the child matches both
  # `old` prefixes. We resolve by LONGEST-PREFIX (most-specific) match (Fix #2):
  # the item belongs to its DEEPEST selected folder, so `Docs/Sub/a.png` follows
  # the `Docs/Sub → …` mapping — deterministically, regardless of pair order
  # (first-match-wins was ambiguous). Mirrors `Attachments.rename_folder/4`'s
  # prefix-slice derivation, preserving nesting.
  #
  # Scoped to the ATTACHMENT leg: aligning the NOTES leg's own
  # overlapping-selection behavior is a separate pre-existing concern.
  #
  # Public under `@doc false` purely as a test seam — going through `batch_move/4`
  # is order-dependent (the notes leg can rewrite the pair set mid-cascade), so a
  # determinism unit test needs to drive the resolver with a fixed pair set.
  @doc false
  @spec resolve_attachment_target(String.t(), [{String.t(), String.t()}]) ::
          {:ok, String.t()} | :no_match
  def resolve_attachment_target(path, pairs), do: rename_target(path, pairs)

  defp rename_target(path, pairs) do
    pairs
    |> Enum.flat_map(fn {old, new} ->
      old = String.trim_trailing(old, "/")
      new = String.trim_trailing(new, "/")
      prefix = old <> "/"

      if String.starts_with?(path, prefix) do
        [{String.length(old), new <> String.slice(path, String.length(old)..-1//1)}]
      else
        []
      end
    end)
    |> case do
      [] -> :no_match
      matches -> {:ok, matches |> Enum.max_by(&elem(&1, 0)) |> elem(1)}
    end
  end
end
