defmodule Engram.Folders.Rows do
  @moduledoc """
  The one place that reads and writes `folders` rows (migration 20261029000000):
  key derivation, name encryption, find-or-create of a path, subtree lookups,
  rename, soft delete and restore.

  Every function that touches the table MUST run inside the caller's
  `Repo.with_tenant/2` (the table has FORCE row security). Writers call
  `ensure/4` (or `ensure_all/3`) inside the transaction that writes the note or
  attachment and set its `folder_ref_id` from the result in the same write, so
  the composite foreign key finds the row. Nothing derives it in the database
  (the `notes_set_folder_ref` trigger was dropped in R9 release D).

  Names are one path SEGMENT, encrypted under the account's per-user DEK with
  AAD `Crypto.aad_for_row(:folders, :name, id)` (the key scheme of
  `notes.folder_ciphertext`). `name_hmac` lives in its own domain so a segment
  hash never equals a `path_hmac`. No writer sets the whole-path hash column (S6 step 3,
  release J): every reader finds a row by its parent chain. The column stays
  for the rollback target, release I, until the next release drops it.

  The stored paths (`notes.path_*` / `folder_*`, attachment `path_*`) stay
  authoritative and are still written everywhere; a folder row is a second,
  derived key (see `Engram.DataMigrations.FolderTable`, which heals whatever
  the previous release wrote).
  """

  import Ecto.Query

  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.DataMigrations.FolderTable
  alias Engram.Folders.{Folder, WalkSql}
  alias Engram.Logger.Metadata
  alias Engram.Notes.Helpers
  alias Engram.Repo
  alias Engram.Search.NameTerms

  require Logger
  require WalkSql

  # ---- keys and names (pure) ----------------------------------------------

  @doc "HMAC of one path segment, in the folder-name domain."
  @spec name_hmac(binary(), String.t()) :: binary()
  defdelegate name_hmac(filter_key, segment), to: Folder

  @doc "HMAC of a whole folder path: a marker's `folder_hmac`."
  @spec path_hmac(binary(), String.t()) :: binary()
  def path_hmac(filter_key, path), do: Crypto.hmac_field(filter_key, path)

  @doc """
  Decrypts one row-bound envelope, `table.column` of the row `id` (raw 16
  bytes, as Postgrex returns it) at `dek_version`, under `dek`:
  `{:ok, plaintext}`, or `:error` for a missing or undecryptable one.
  """
  @spec decrypt_field(binary(), atom(), atom(), binary(), integer(), binary() | nil, binary()) ::
          {:ok, binary()} | :error
  def decrypt_field(dek, table, column, id, dek_version, ct, nonce) do
    aad =
      if Crypto.aad_bound?(dek_version),
        do: Crypto.aad_for_row(table, column, Ecto.UUID.load!(id)),
        else: <<>>

    case ct && Envelope.decrypt(ct, nonce, dek, aad) do
      {:ok, plaintext} -> {:ok, plaintext}
      _ -> :error
    end
  end

  @doc "Encrypts a segment for the folder row `id` (a canonical UUID string)."
  @spec encrypt_name(<<_::256>>, binary(), binary()) :: {binary(), binary()}
  def encrypt_name(dek, id, segment),
    do: Envelope.encrypt(segment, dek, Crypto.aad_for_row(:folders, :name, id))

  @doc "Decrypts a folder row's name. `{:ok, segment} | :error`."
  @spec decrypt_name(binary(), String.t(), integer(), binary(), binary()) ::
          {:ok, String.t()} | :error
  def decrypt_name(dek, id, dek_version, ct, nonce) do
    aad =
      if Crypto.aad_bound?(dek_version), do: Crypto.aad_for_row(:folders, :name, id), else: <<>>

    Envelope.decrypt(ct, nonce, dek, aad)
  end

  @doc "The parent path of `path` (\"\" for a folder at the root)."
  @spec parent_path(String.t()) :: String.t()
  def parent_path(path), do: Helpers.extract_folder(path)

  @doc """
  `counts` with `path` and the folders above it, up to but without `stop` ("" is
  the root), each at 0 unless already there. It climbs only to the first folder
  already there (its own ancestors are added on its own turn), so filling a
  whole map costs one step per folder, not one per folder and depth.
  """
  @spec put_with_ancestors(%{String.t() => integer()}, String.t(), String.t()) ::
          %{String.t() => integer()}
  def put_with_ancestors(counts, path, stop \\ "")
  def put_with_ancestors(counts, stop, stop), do: counts

  def put_with_ancestors(counts, path, stop) do
    counts = Map.put_new(counts, path, 0)
    parent = parent_path(path)
    if is_map_key(counts, parent), do: counts, else: put_with_ancestors(counts, parent, stop)
  end

  @doc """
  The id of `vault_id`'s root folder row: the vault's own id (S6 step 1,
  Engram#2523). The root row has `parent_id` NULL and the empty name, and
  no children: top-level folders keep `parent_id` NULL. A note at the root
  may name it in `folder_ref_id` (a writer from step 1b on) or carry NULL
  (every earlier writer); every reader takes both as the root, so a root
  reference is recognized with no lookup (`n.folder_ref_id = n.vault_id`).
  """
  @spec root_id(Ecto.UUID.t()) :: Ecto.UUID.t()
  def root_id(vault_id), do: vault_id

  @doc """
  A folder reference as listings and the wire show it: nil at the root,
  whether the row names the root row (`root_id/1`) or nothing.
  """
  @spec public_ref(Ecto.UUID.t() | nil, Ecto.UUID.t()) :: Ecto.UUID.t() | nil
  def public_ref(vault_id, vault_id), do: nil
  def public_ref(ref, _vault_id), do: ref

  @doc "Every ancestor path of `path`, shallowest first, `path` itself last."
  @spec prefixes(String.t()) :: [String.t()]
  def prefixes(path) do
    path
    |> String.split("/", trim: true)
    |> Enum.scan(fn seg, acc -> acc <> "/" <> seg end)
  end

  # ---- attachment references ----------------------------------------------

  @doc """
  The columns that point an attachment at its folder row `ref` (nil at the
  root), stamped with the `path_nonce` of the path the folder was taken from.
  Every writer of `attachments.folder_ref_id` goes through here: a reference is
  trusted only while its stamp equals the row's `path_nonce`
  (`attachment_ref_current/0`), so a writer that rewrites the path without this
  (the previous release, a raw update) leaves a mismatch that readers check by
  path and `Engram.Bookkeeping.Drain` heals through `attachments_folder_ref_stale`.
  """
  @spec attachment_ref(Ecto.UUID.t() | nil, binary()) :: keyword()
  def attachment_ref(ref, path_nonce) when is_binary(path_nonce),
    do: [folder_ref_id: ref, folder_ref_stamp: path_nonce]

  @doc """
  The stamp a path re-encryption that keeps the folder (a DEK rotation) carries
  forward: `[folder_ref_stamp: new_nonce]` if the reference was current under
  `old_nonce`, else nothing (a stale reference stays stale for the drain).
  """
  @spec carry_attachment_ref(binary() | nil, binary(), binary()) :: keyword()
  def carry_attachment_ref(stamp, old_nonce, new_nonce)
  def carry_attachment_ref(stamp, stamp, new_nonce), do: [folder_ref_stamp: new_nonce]
  def carry_attachment_ref(_stamp, _old_nonce, _new_nonce), do: []

  @doc """
  The stamp `FolderTable` leaves on an attachment whose path did not decrypt
  under `path_nonce`: the nonce behind a 0 byte. It is excluded from
  `attachments_folder_ref_stale`, so the drain does not re-run the user
  forever. A folder reader takes such a row only by the reference it still
  carries (`attachment_ref_placed/0`) and counts it unreadable (a refusal, an
  orphan log); one with no reference is in no folder. A writer's fresh nonce
  ends it.
  """
  @spec unreadable_attachment_stamp(binary()) :: nonempty_binary()
  def unreadable_attachment_stamp(path_nonce), do: <<0>> <> path_nonce

  @doc "`a.folder_ref_stamp = a.path_nonce` on the attachment bound as `:a`."
  @spec attachment_ref_current() :: Ecto.Query.dynamic_expr()
  def attachment_ref_current,
    do: dynamic([a: a], a.folder_ref_stamp == a.path_nonce)

  @doc """
  The rows whose reference places them in a folder, on the attachment bound
  as `:a`: a current reference, or one `FolderTable` stamped unreadable
  (`unreadable_attachment_stamp/1`), which the caller counts unreadable.
  """
  @spec attachment_ref_placed() :: Ecto.Query.dynamic_expr()
  def attachment_ref_placed,
    do:
      dynamic(
        [a: a],
        ^attachment_ref_current() or
          fragment("? = ('\\x00'::bytea || ?)", a.folder_ref_stamp, a.path_nonce)
      )

  # ---- find-or-create ------------------------------------------------------

  @doc """
  Finds or creates the live folder row for `folder` ("A/B/C") in `vault_id`,
  creating missing ancestors, and returns the leaf's id. The root (""):
  `{:ok, nil}`, or its row (`ensure_root/2`) with `root: true`.

  Safe against a concurrent creator: every insert is `ON CONFLICT DO NOTHING`
  (no error, so no aborted transaction, no savepoint needed) and a lost race
  is resolved by reading the winner's row. Call it from a transaction that
  holds no other lock a second creator could wait on, in a stable order
  (`ensure_all/3` sorts).

  Options: `explicit: marker_id` makes the leaf an explicit folder that keeps
  the marker's UUID (the backfill's rule); an existing live row is marked
  explicit and keeps its own id. `cap: fun` is the plan's folder limit, called
  only when a row is missing (nil: none). If the missing rows would pass it,
  nothing is written: `{:error, {:folders_cap_reached, limit, count}}`. Hold
  the vault seq lock for an exact answer.
  """
  @spec ensure(map(), Ecto.UUID.t(), String.t(), keyword()) ::
          {:ok, Ecto.UUID.t() | nil} | {:error, term()}
  def ensure(user, vault_id, folder, opts \\ [])

  def ensure(user, vault_id, folder, opts) do
    case normalize(folder) do
      "" ->
        if opts[:root], do: ensure_root(user, vault_id), else: {:ok, nil}

      path ->
        targets = %{path => Keyword.get(opts, :explicit)}

        with {:ok, ids} <- ensure_set(user, vault_id, targets, true, opts[:cap]),
             do: {:ok, ids[path]}
    end
  end

  @doc """
  Finds or creates `vault_id`'s root row (`root_id/1`: the vault's id, no
  parent, the empty name) and returns its id. One `INSERT .. ON CONFLICT DO
  NOTHING` (the primary key, or the root's slot in `folders_live_name`), so
  a concurrent creator neither raises nor aborts the transaction. Note
  writers reach it through `ensure/4` and `ensure_all/4` with `root: true`
  (S6 step 1b); attachments keep a NULL root reference until their own step.
  """
  @spec ensure_root(map(), Ecto.UUID.t()) :: {:ok, Ecto.UUID.t()} | {:error, term()}
  def ensure_root(user, vault_id) do
    # The common case, the row exists: one primary-key probe, no encrypt.
    if Repo.exists?(from(f in Folder, where: f.id == ^root_id(vault_id))),
      do: {:ok, root_id(vault_id)},
      else: create_root(user, vault_id)
  end

  defp create_root(user, vault_id) do
    with {:ok, dek} <- Crypto.get_dek(user),
         {:ok, fk} <- Crypto.dek_filter_key(user) do
      ctx = %{user_id: user.id, vault_id: vault_id, dek: dek, fk: fk}
      id = root_id(vault_id)

      if insert(ctx, id, nil, "", false) == 1, do: put_names(ctx, [{id, ""}], :new)

      {:ok, id}
    end
  end

  @doc """
  The one form of a folder path: "A//B", "/A/" and "A/B/" name the same folders
  `prefixes/1` walks (it drops empty segments), so key every result by this.
  """
  @spec normalize(String.t()) :: String.t()
  def normalize(folder), do: folder |> String.split("/", trim: true) |> Enum.join("/")

  # Both entry points below are `ensure/4` for a set: one code path, set-based.
  defp ensure_set(user, vault_id, targets, stamp? \\ true, cap \\ nil) do
    targets = Map.delete(targets, "")

    if map_size(targets) == 0 do
      {:ok, %{}}
    else
      with {:ok, dek} <- Crypto.get_dek(user),
           {:ok, fk} <- Crypto.dek_filter_key(user),
           ctx = %{user_id: user.id, vault_id: vault_id, dek: dek, fk: fk},
           {paths, known} = known_paths(ctx, targets),
           :ok <- check_cap(ctx, Enum.count(paths, &is_nil(known[&1])), cap) do
        ids = resolve_all(ctx, targets, paths, known)
        # A marker's row, stamped like FolderMarkerDelete stamped every
        # marker-era row: since release J writes no folder path hash, release
        # I's reconcile (a rollback target) would clear it unstamped.
        if stamp?,
          do:
            stamp_unseq(for {folder, marker} <- targets, marker, id <- [ids[folder]], id, do: id)

        {:ok, ids}
      end
    end
  end

  @doc """
  `ensure/4` for many folders: `{:ok, %{folder => id}}`, in a fixed number of
  statements (one read of every path and ancestor, one insert per depth
  level). Rows go in sorted, so two concurrent batches create shared
  ancestors in the same order and cannot deadlock on each other's
  unique-index entries. `root: true` maps the root to its row
  (`ensure_root/2`, after the folders), as `ensure/4`'s option does.
  """
  @spec ensure_all(map(), Ecto.UUID.t(), [String.t()], keyword()) ::
          {:ok, %{String.t() => Ecto.UUID.t() | nil}} | {:error, term()}
  def ensure_all(user, vault_id, folders, opts \\ []) do
    with {:ok, ids} <- ensure_set(user, vault_id, Map.new(folders, &{normalize(&1), nil})),
         {:ok, root} <- root_ref(user, vault_id, folders, opts) do
      {:ok, Map.new(folders, &{&1, Map.get(ids, normalize(&1)) || root_of(&1, root)})}
    end
  end

  @doc "`ensure/4` with no `cap`: the id, or a raise (`ensure_all!/4`)."
  @spec ensure!(map(), Ecto.UUID.t(), String.t(), keyword()) :: Ecto.UUID.t() | nil
  def ensure!(user, vault_id, folder, opts \\ []) do
    # With no cap, the key is all that can fail.
    user |> ensure(vault_id, folder, opts) |> Crypto.unwrap_key!()
  end

  @doc """
  `ensure_all/4` in a write that already holds its rows: the ids, or a raise
  (`Crypto.DekUnavailableError`) that rolls the write back.
  """
  @spec ensure_all!(map(), Ecto.UUID.t(), [String.t()], keyword()) ::
          %{String.t() => Ecto.UUID.t() | nil}
  def ensure_all!(user, vault_id, folders, opts \\ []) do
    user |> ensure_all(vault_id, folders, opts) |> Crypto.unwrap_key!()
  end

  defp root_ref(user, vault_id, folders, opts) do
    if opts[:root] && Enum.any?(folders, &(normalize(&1) == "")),
      do: ensure_root(user, vault_id),
      else: {:ok, nil}
  end

  defp root_of(folder, root), do: if(normalize(folder) == "", do: root)

  @doc """
  Makes each `{folder, marker_id}` an explicit folder keeping the marker's UUID
  (see the `explicit:` option of `ensure/4`). Sorted for the reason
  `ensure_all/3` is.
  """
  @spec ensure_markers(map(), Ecto.UUID.t(), [{String.t(), Ecto.UUID.t()}]) :: :ok
  def ensure_markers(user, vault_id, markers), do: ensure_markers(user, vault_id, markers, true)

  # `stamp?` false: the caller stamps the rows itself (`make_explicit/3`, with
  # the vault seq), so they are written once.
  defp ensure_markers(user, vault_id, markers, stamp?) do
    targets =
      markers
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.reverse()
      |> Map.new(fn {folder, marker_id} -> {normalize(folder), marker_id} end)

    # With no cap, the key is all that can fail.
    _ = user |> ensure_set(vault_id, targets, stamp?) |> Crypto.unwrap_key!()
    :ok
  end

  # Every path `targets` needs, ancestors too, and the ids of those there now.
  defp known_paths(ctx, targets) do
    paths = targets |> Map.keys() |> Enum.flat_map(&prefixes/1) |> Enum.uniq()
    {paths, walk_ids(ctx.user_id, ctx.fk, ctx.vault_id, paths)}
  end

  defp check_cap(_ctx, 0, _cap), do: :ok
  defp check_cap(_ctx, _missing, nil), do: :ok

  defp check_cap(ctx, missing, cap) when is_function(cap, 0) do
    limit = cap.()
    count = limit && count_held(ctx.user_id, ctx.vault_id, limit, missing)

    if limit && count + missing > limit,
      do: {:error, {:folders_cap_reached, limit, count}},
      else: :ok
  end

  @doc """
  Whether the vault holds more folders than `cap`, counted as a create counts
  them (rows no listing shows take no place). Runs inside the caller's tenant
  transaction.
  """
  @spec over_cap?(Ecto.UUID.t(), Ecto.UUID.t(), non_neg_integer()) :: boolean()
  def over_cap?(user_id, vault_id, cap), do: count_held(user_id, vault_id, cap + 1, 1) > cap

  # How many folders the vault holds against `limit`, before `missing` more.
  # A folder whose last note or file went away keeps its row, and no listing
  # shows it: such a row must not take a place the user cannot free. The rows
  # are counted first, a bounded read; which of them count is asked only when
  # the rows alone would refuse.
  defp count_held(user_id, vault_id, limit, missing) do
    rows = from(f in live_folders(user_id, vault_id), select: f.id)
    count = count_to(rows, limit)

    if count + missing <= limit do
      count
    else
      explicit = count_to(where(rows, [f], f.explicit), limit)
      if explicit >= limit, do: explicit, else: count_listed(user_id, vault_id)
    end
  end

  defp count_to(ids, limit),
    do: Repo.aggregate(limit(ids, ^limit), :count, prepare: :unnamed)

  # The vault's live rows, the root aside.
  defp live_folders(user_id, vault_id) do
    from(f in scoped(user_id, vault_id),
      where: is_nil(f.deleted_at) and f.id != ^root_id(vault_id)
    )
  end

  # The folders a listing shows: explicit, or holding a live note or file, or
  # above one of those.
  defp count_listed(user_id, vault_id) do
    explicit = from(f in live_folders(user_id, vault_id), where: f.explicit, select: %{id: f.id})

    notes =
      from(n in live_note_refs(),
        where: n.user_id == ^user_id and n.vault_id == ^vault_id,
        select: %{id: n.folder_ref_id}
      )

    files =
      from(a in live_file_refs(),
        where: a.user_id == ^user_id and a.vault_id == ^vault_id,
        select: %{id: a.folder_ref_id}
      )

    up =
      from(f in Folder,
        join: h in "folder_held",
        on: f.id == h.id,
        where: not is_nil(f.parent_id),
        select: %{id: f.parent_id}
      )

    # UNION drops repeats, so each folder is walked once.
    held = explicit |> union(^notes) |> union(^files) |> union(^up)

    from(h in "folder_held",
      where: h.id != type(^root_id(vault_id), Ecto.UUID),
      select: count()
    )
    |> recursive_ctes(true)
    |> with_cte("folder_held", as: ^held)
    |> Repo.one(prepare: :unnamed)
  end

  @doc """
  Splits `folders`, in order, into those that fit under `cap` (nil: none) and
  those that do not, and says how many the vault holds (nil when that did not
  matter). A folder costs its missing rows, ancestors too; one that is there
  already always fits. Runs inside the caller's tenant transaction.
  """
  @spec split_fitting(map(), Ecto.UUID.t(), [String.t()], non_neg_integer() | nil) ::
          {[String.t()], [String.t()], non_neg_integer() | nil}
  def split_fitting(_user, _vault_id, folders, nil), do: {folders, [], nil}

  def split_fitting(user, vault_id, folders, cap) do
    known = ids_by_path(user, vault_id, folders |> Enum.flat_map(&prefixes/1) |> Enum.uniq())
    missing = for {path, nil} <- known, into: MapSet.new(), do: path

    if MapSet.size(missing) == 0 do
      {folders, [], nil}
    else
      count = count_held(user.id, vault_id, cap, MapSet.size(missing))
      room = max(cap - count, 0)

      {fit, past, _} =
        Enum.reduce(folders, {[], [], {missing, room}}, fn folder, {fit, past, {missing, room}} ->
          new = Enum.filter(prefixes(folder), &MapSet.member?(missing, &1))

          if length(new) <= room,
            do:
              {[folder | fit], past,
               {MapSet.difference(missing, MapSet.new(new)), room - length(new)}},
            else: {fit, [folder | past], {missing, room}}
        end)

      {Enum.reverse(fit), Enum.reverse(past), count}
    end
  end

  # `targets`: %{folder => marker id | nil}. Returns %{folder => leaf id}.
  # One walk of every prefix down the parent chain (`walk_ids/4`, the readers'
  # walk, so a writer and a reader always agree on which row a path names),
  # then one insert per depth level (parents first).
  defp resolve_all(ctx, targets) do
    {paths, known} = known_paths(ctx, targets)
    resolve_all(ctx, targets, paths, known)
  end

  defp resolve_all(ctx, targets, paths, known) do
    ids =
      paths
      |> Enum.filter(&is_nil(known[&1]))
      |> Enum.group_by(&length(String.split(&1, "/")))
      |> Enum.sort()
      |> Enum.reduce(known, fn {_depth, level}, ids ->
        create_level(ctx, Enum.sort(level), ids, targets)
      end)

    # A row that was already there becomes explicit when a marker names it.
    mark_explicit(for {folder, marker} <- targets, marker, id <- [known[folder]], id, do: id)

    Map.new(targets, fn {folder, _} -> {folder, ids[folder]} end)
  end

  # Inserts the missing rows of one depth in one statement per chunk. A row the
  # insert did not write (a racing creator, a marker id that names a row
  # elsewhere) goes through `step/5`, which reads, repairs or moves it.
  defp create_level(ctx, level, ids, targets) do
    rows =
      Enum.map(level, fn path ->
        parent = ids[parent_path(path)]
        marker = Map.get(targets, path)
        segment = segment(path)
        id = marker || mint_id()

        {path, parent, marker, id, build_row(ctx, id, parent, segment, marker != nil)}
      end)

    written =
      rows
      |> Enum.chunk_every(1_000)
      |> Enum.flat_map(fn chunk ->
        {_, ret} =
          Repo.insert_all(Folder, Enum.map(chunk, &elem(&1, 4)),
            on_conflict: :nothing,
            returning: [:id]
          )

        Enum.map(ret, & &1.id)
      end)
      |> MapSet.new()

    put_names(
      ctx,
      for({path, _, _, id, _} <- rows, MapSet.member?(written, id), do: {id, segment(path)}),
      :new
    )

    Enum.reduce(rows, ids, fn {path, parent, marker, id, _row}, ids ->
      if MapSet.member?(written, id),
        do: Map.put(ids, path, id),
        else: Map.put(ids, path, step(ctx, parent, path, marker, 3, false))
    end)
  end

  # One level: the live row for `path` under `parent_id`, created if absent.
  # The insert goes first (DO NOTHING), so the common case, a folder that is not
  # there yet, costs one statement; a row that is already there (found by the
  # live-name index, or one a racing creator just committed) is read after.
  defp step(ctx, parent_id, path, explicit, attempts, insert? \\ true) do
    segment = segment(path)
    name_h = name_hmac(ctx.fk, segment)
    id = explicit || mint_id()

    case if(insert?,
           do: insert(ctx, id, parent_id, segment, explicit != nil),
           else: 0
         ) do
      1 ->
        put_names(ctx, [{id, segment}], :new)
        id

      0 ->
        case live_child(ctx.vault_id, parent_id, name_h) do
          %{id: found} = row ->
            repair(row, explicit)
            found

          # No live row, yet the insert wrote nothing: `explicit` names a row
          # that exists elsewhere (tombstoned, or moved). Move it here, retry.
          nil when attempts > 0 ->
            revive_or_retry(ctx, explicit, parent_id, segment, name_h)
            step(ctx, parent_id, path, explicit, attempts - 1)

          nil ->
            raise "folders: could not find or create #{inspect(path)} after retries"
        end
    end
  end

  # The live rows named `name_h` under `parent_id` (at most one: the unique index).
  defp siblings(vault_id, parent_id, name_h) do
    query = from(f in Folder, where: f.vault_id == ^vault_id and f.name_hmac == ^name_h)

    if parent_id,
      do: where(query, [f], f.parent_id == ^parent_id and is_nil(f.deleted_at)),
      else: where(query, [f], is_nil(f.parent_id) and is_nil(f.deleted_at))
  end

  # The probe selects only `id`, so it is index-only on
  # `folders_live_name_ids`, never a read of every sibling (`WalkSql`); the
  # row is then read by its primary key under the same live predicate, so a
  # row tombstoned or moved between the two reads is not returned. Two
  # statements, not an `IN (subquery)`: the planner joins that against the
  # tenant's folders (`folders_user`, the average-tenant estimate). Only a
  # conflicted insert gets here.
  defp live_child(vault_id, parent_id, name_h) do
    probe = siblings(vault_id, parent_id, name_h)

    case Repo.one(select(probe, [f], f.id)) do
      nil ->
        nil

      id ->
        Repo.one(
          from(f in probe,
            where: f.id == ^id,
            select: %{id: f.id, explicit: f.explicit}
          )
        )
    end
  end

  # A row another writer made may lack the explicit flag a marker gives it.
  defp repair(%{id: id, explicit: explicit?}, marker) do
    if marker && !explicit? do
      from(f in Folder, where: f.id == ^id)
      |> Repo.update_all(set: [explicit: true, updated_at: now()])
    end

    :ok
  end

  defp mark_explicit([]), do: :ok

  defp mark_explicit(ids) do
    from(f in Folder, where: f.id in ^ids and not f.explicit)
    |> Repo.update_all(set: [explicit: true, updated_at: now()])

    :ok
  end

  defp build_row(ctx, id, parent_id, segment, explicit?) do
    {ct, nonce} = encrypt_name(ctx.dek, id, segment)
    now = now()

    %{
      id: id,
      user_id: ctx.user_id,
      vault_id: ctx.vault_id,
      parent_id: parent_id,
      name_ciphertext: ct,
      name_nonce: nonce,
      # Its terms are written by `put_names/3` in the same transaction.
      name_terms_stamp: NameTerms.stamp(name_hmac(ctx.fk, segment)),
      dek_version: Crypto.row_version_aad_bound(),
      explicit: explicit?,
      inserted_at: now,
      updated_at: now
    }
    |> Map.merge(Map.new(Folder.name_keys(ctx.fk, segment, nonce)))
  end

  defp insert(ctx, id, parent_id, segment, explicit?) do
    {n, _} =
      Repo.insert_all(Folder, [build_row(ctx, id, parent_id, segment, explicit?)],
        on_conflict: :nothing
      )

    n
  end

  # An insert that wrote nothing hit the live-name index (the next `step` read
  # finds that row) or the primary key: a marker's UUID already names a row,
  # tombstoned or at another place. Move it here.
  defp revive_or_retry(_ctx, nil, _parent_id, _segment, _name_h), do: :ok

  defp revive_or_retry(ctx, id, parent_id, segment, name_h) do
    {ct, nonce} = encrypt_name(ctx.dek, id, segment)

    free = siblings(ctx.vault_id, parent_id, name_h) |> where([f], f.id != ^id)

    {_moved, _} =
      from(f in Folder,
        where: f.id == ^id and f.vault_id == ^ctx.vault_id and not exists(subquery(free))
      )
      |> Repo.update_all(
        set:
          [
            parent_id: parent_id,
            name_ciphertext: ct,
            name_nonce: nonce,
            dek_version: Crypto.row_version_aad_bound(),
            explicit: true,
            deleted_at: nil,
            delete_op_id: nil,
            updated_at: now()
          ] ++ Folder.name_keys(ctx.fk, segment, nonce)
      )

    put_names(ctx, [{id, segment}])
  end

  # The folder name writers' `name_terms` hook (create, revive, rename): only
  # the rows whose name was just written, never their descendants.
  defp put_names(ctx, refs),
    do:
      NameTerms.put_folders(
        ctx.user_id,
        ctx.fk,
        for({id, seg} <- refs, do: {id, ctx.vault_id, seg})
      )

  # Rows just inserted by `build_row/6`, which set their stamp: the terms only.
  defp put_names(ctx, refs, :new),
    do:
      NameTerms.put_folders(
        ctx.user_id,
        ctx.fk,
        for({id, seg} <- refs, do: {id, ctx.vault_id, seg}),
        :new
      )

  defp segment(path), do: path |> String.split("/") |> List.last()

  # ---- subtree -------------------------------------------------------------
  #
  # Every reader below finds a folder by walking its path's segments down the
  # parent chain (`ids_by_path/3`), never by a stored path hash: from S5 a folder
  # rename rewrites one row, so a descendant's stored path hash goes stale
  # (O(1) folder rename plan, Gap A, Engram#2523). Writers find rows the same
  # way (S6 step 3) and write no hash.

  @doc """
  The live folder rows at `folders` and every live descendant, shallowest
  first, as `Folder` structs (names still encrypted). The recursive walk is
  over folder rows only, so its cost is the number of folders, never notes.
  """
  @spec subtree(map(), Ecto.UUID.t(), [String.t()]) :: [Folder.t()]
  def subtree(user, vault_id, folders), do: user |> subtree_at(vault_id, folders) |> elem(1)

  # `subtree/3` plus `%{root id => the asked path}`, the seed `chain_names/3`
  # derives every row's current path from.
  defp subtree_at(user, vault_id, folders) do
    at =
      for {path, id} <- ids_by_path(user, vault_id, folders),
          id,
          into: %{},
          do: {id, normalize(path)}

    rows = vault_id |> subtree_query(Map.keys(at)) |> Repo.all() |> Enum.uniq_by(& &1.id)
    {at, rows}
  end

  @doc "`subtree/3`'s ids only: what a reader joins notes on."
  @spec subtree_refs(map(), Ecto.UUID.t(), [String.t()]) :: [%{id: Ecto.UUID.t()}]
  def subtree_refs(user, vault_id, folders) do
    from(f in subtree_query(vault_id, roots(user, vault_id, folders)), select: %{id: f.id})
    |> Repo.all()
    |> Enum.uniq_by(& &1.id)
  end

  @doc """
  `%{id => path}` for every row of `subtree/3`, each row's CURRENT path: the
  asked folder for a root, its parent's path plus its own decrypted name
  below. A row whose name, or an ancestor's within the subtree, will not
  open maps to nil (it is still in the subtree; it has no path to compare).
  Costs the subtree's folders (one walk, one read, one decrypt per row),
  never notes. Runs inside the caller's tenant transaction.
  """
  @spec subtree_paths(map(), Ecto.UUID.t(), [String.t()]) :: %{
          Ecto.UUID.t() => String.t() | nil
        }
  def subtree_paths(user, vault_id, folders) do
    case subtree_at(user, vault_id, folders) do
      {_at, []} ->
        %{}

      {at, rows} ->
        # An unreadable vault is not an empty folder: no DEK raises.
        paths = chain_names(Crypto.dek!(user), rows, at)
        Map.new(rows, &{&1.id, Map.get(paths, &1.id)})
    end
  end

  @doc "The ids of the live rows at exactly `folders` (no descendants)."
  @spec ids_at(map(), Ecto.UUID.t(), [String.t()]) :: [Ecto.UUID.t()]
  def ids_at(user, vault_id, folders), do: roots(user, vault_id, folders)

  @doc """
  The folders that sat beside a folder a write created since `since`: `{parent
  path, names}`, at most `limit`, for the topmost such folder on the way to
  `path`; nil when every one is older. Index probes only, never a scan of the
  vault's folders. Runs inside the caller's tenant transaction.
  """
  @spec beside_new(map(), Ecto.UUID.t(), String.t(), DateTime.t(), pos_integer()) ::
          {String.t(), [String.t()]} | nil
  def beside_new(user, vault_id, path, since, limit) do
    paths = prefixes(path)
    ids = ids_by_path(user, vault_id, paths)
    known = ids |> Map.values() |> Enum.reject(&is_nil/1)

    new =
      from(f in scoped(user.id, vault_id),
        where: f.id in ^known and f.inserted_at >= ^since,
        select: {f.id, f.parent_id}
      )
      |> Repo.all(prepare: :unnamed)
      |> Map.new()

    with top when is_binary(top) <- Enum.find(paths, &is_map_key(new, ids[&1])),
         [_ | _] = names <- names_under(user, vault_id, new[ids[top]], Map.keys(new), limit),
         do: {parent_path(top), names},
         else: (_none -> nil)
  end

  defp names_under(user, vault_id, parent_id, except, limit) do
    under =
      if parent_id,
        do: dynamic([f], f.parent_id == ^parent_id),
        else: dynamic([f], is_nil(f.parent_id) and f.id != ^root_id(vault_id))

    rows =
      from(f in scoped(user.id, vault_id),
        where: ^under,
        where: is_nil(f.deleted_at) and f.id not in ^except,
        # The key order of the name indexes. An order that ends in `id` alone
        # could walk the primary key, so every tenant's folders.
        order_by: [f.parent_id, f.name_hmac],
        limit: ^limit,
        select: %{
          id: f.id,
          dek_version: f.dek_version,
          ct: f.name_ciphertext,
          nonce: f.name_nonce
        }
      )
      |> Repo.all(prepare: :unnamed)

    for {:ok, name} <- decrypt_names(Crypto.dek!(user), rows), do: name
  end

  defp roots(user, vault_id, folders) do
    user
    |> ids_by_path(vault_id, folders)
    |> Map.values()
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # A cycle in `parent_id` is cut at this depth (`WalkSql.max_depth/0`).
  @max_depth WalkSql.max_depth()

  @doc """
  `%{path => id}` for the live rows at `paths`, read only (`ensure_all/3`
  without the create): a path with no live row maps to nil, as does the root.

  A path is found by walking its segments down from the root, never by
  a stored path hash, so a row under a dead or missing ancestor has no path.
  ONE statement (`WalkSql.walk_many/0`) for all of `paths`: one probe of
  `folders_live_name_ids` per distinct prefix (O(sum of depths), shared
  prefixes once), never a scan of a vault's or a tenant's folders. Sent
  unnamed, so each call is planned with the tenant's own statistics (see
  `WalkSql`). Runs inside the caller's tenant transaction.

  A user with no key has no folders. A key that exists but does not load
  raises (`Crypto.dek_or_nil!/1`): "no such folder" would let a delete report
  a folder gone that is still there.
  """
  @spec ids_by_path(Engram.Accounts.User.t(), Ecto.UUID.t(), [String.t()]) :: %{
          String.t() => Ecto.UUID.t() | nil
        }
  def ids_by_path(user, vault_id, paths) do
    user |> find_ids(vault_id, paths) |> Crypto.unwrap_key!()
  end

  @doc """
  `ids_by_path/3` with the key error as a value, for a reader that runs after
  the write it reports on, or inside its transaction: a raise there would fail
  a write that landed, or roll it back.
  """
  @spec find_ids(map(), Ecto.UUID.t(), [String.t()]) ::
          {:ok, %{String.t() => Ecto.UUID.t() | nil}} | {:error, term()}
  def find_ids(user, vault_id, paths) do
    case Crypto.dek_filter_key(user) do
      {:ok, fk} -> {:ok, walk_ids(user.id, fk, vault_id, paths)}
      {:error, :no_dek} -> {:ok, Map.new(paths, &{&1, nil})}
      {:error, _reason} = err -> err
    end
  end

  # `ids_by_path/3` under a filter key the caller already holds (the writers'
  # `resolve_all/2` too).
  defp walk_ids(user_id, fk, vault_id, paths) do
    prefixes = paths |> Enum.flat_map(&prefixes/1) |> Enum.uniq()

    if prefixes == [] do
      Map.new(paths, &{&1, nil})
    else
      index = prefixes |> Enum.with_index(1) |> Map.new()

      found =
        from(
          w in fragment(
            WalkSql.walk_many(),
            ^Enum.to_list(1..length(prefixes)),
            ^Enum.map(prefixes, &Map.get(index, parent_path(&1), 0)),
            ^Enum.map(prefixes, &name_hmac(fk, segment(&1))),
            type(^user_id, Ecto.UUID),
            type(^vault_id, Ecto.UUID),
            type(^user_id, Ecto.UUID),
            type(^vault_id, Ecto.UUID)
          ),
          select: {w.i, type(w.id, Ecto.UUID)}
        )
        |> Repo.all(prepare: :unnamed)
        |> Map.new()

      Map.new(paths, &{&1, Map.get(found, index[normalize(&1)])})
    end
  end

  @doc """
  The full path of the live folder row `id`, from its chain of parents up to
  the root (`paths_by_ids/3` for one id). `{:error, :not_found}` when the
  row, or any ancestor, is missing or dead, or a name will not open. A key
  that does not load raises: "not found" ends a client's folder op for good.
  """
  @spec path_by_id(map(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, String.t()} | {:error, :not_found}
  def path_by_id(user, vault_id, id) do
    with dek when is_binary(dek) <- Crypto.dek_or_nil!(user),
         %{^id => path} <- paths_by_ids(dek, vault_id, [id]) do
      {:ok, path}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  `%{id => full path}` for the live folder rows `ids` of `vault_id`, under
  the account's `dek`: `chain_rows/2` then `chain_paths/3`. Runs inside the
  caller's tenant transaction.
  """
  @spec paths_by_ids(binary(), Ecto.UUID.t(), [Ecto.UUID.t()], keyword()) :: %{
          Ecto.UUID.t() => String.t()
        }
  def paths_by_ids(dek, vault_id, ids, opts \\ []),
    do: chain_paths(dek, chain_rows(vault_id, ids, opts), ids)

  @doc """
  The id of the live folder at `path` in `vault_id`, by walking its
  segments down from the root (`Engram.Folders.WalkSql`, the walk the S3
  note lookup embeds), or nil. One statement, one index probe per segment.
  Runs inside the caller's tenant transaction.
  """
  @spec id_by_walk(map(), Ecto.UUID.t(), String.t()) :: Ecto.UUID.t() | nil
  def id_by_walk(user, vault_id, path) do
    with {:ok, fk} <- Crypto.dek_filter_key(user),
         [_ | _] = segs <- String.split(path, "/", trim: true) do
      hmacs = Enum.map(segs, &name_hmac(fk, &1))

      Repo.one(
        from(f in Folder,
          where:
            fragment(
              WalkSql.id_eq(),
              f.id,
              type(^vault_id, Ecto.UUID),
              type(^hmacs, {:array, :binary}),
              type(^vault_id, Ecto.UUID),
              type(^hmacs, {:array, :binary}),
              ^length(hmacs)
            ),
          select: f.id
        )
      )
    else
      _ -> nil
    end
  end

  @doc """
  `chain_rows/3` out of `rows`, every live folder row of the vault (the root
  row too) already read: `ids` and their ancestors, in memory. The rest is
  left out so nobody decrypts the names of folders that hold no note.
  """
  @spec on_chains([map()], [Ecto.UUID.t()]) :: [map()]
  def on_chains(rows, ids) do
    by_id = Map.new(rows, &{&1.id, &1})
    ids |> Enum.reduce(%{}, &climb(by_id, &1, &2)) |> Map.values()
  end

  # Stops at a row already taken, so a shared ancestor is climbed once and a
  # cycle ends.
  defp climb(by_id, id, taken) when is_map_key(by_id, id) and not is_map_key(taken, id) do
    row = Map.fetch!(by_id, id)
    climb(by_id, row.parent_id, Map.put(taken, id, row))
  end

  defp climb(_by_id, _id, taken), do: taken

  @doc """
  The live folder rows on the parent chains of `ids` in `vault_id`, names
  still encrypted (what `chain_paths/3` and `moved_paths/3` take): ONE
  recursive read. The CTE is a UNION, so a shared ancestor is read once: at
  most the distinct ancestors of `ids`, never more than min(the vault's
  folders, `length(ids)` x depth), each step a primary-key probe per row. A dead or
  missing row stops its chain. Runs inside the caller's tenant transaction;
  decrypt outside it.

  `moved_only: true` reads nothing (one probe of `folders_moved_live`) unless
  the vault holds a folder renamed without a cascade (`WalkSql.moved/0`).
  `repo:` another repo (the canary's fleet pool).
  """
  @spec chain_rows(Ecto.UUID.t(), [Ecto.UUID.t()], keyword()) :: [map()]
  def chain_rows(vault_id, ids, opts \\ [])
  def chain_rows(_vault_id, [], _opts), do: []

  def chain_rows(vault_id, ids, opts) do
    leaf =
      from(f in Folder,
        where: f.id in ^Enum.uniq(ids) and f.vault_id == ^vault_id and is_nil(f.deleted_at),
        select: %{
          id: f.id,
          parent_id: f.parent_id,
          dek_version: f.dek_version,
          ct: f.name_ciphertext,
          nonce: f.name_nonce,
          cascaded: f.notes_cascaded,
          seq: f.seq
        }
      )

    leaf =
      if opts[:moved_only],
        do: where(leaf, fragment(WalkSql.moved(), type(^vault_id, Ecto.UUID))),
        else: leaf

    # Each step one primary-key probe per row (a LATERAL LIMIT 1), never a
    # join the planner may hash over the vault's folders; and the CTE
    # carries every column, so no final join reads the tenant's folders.
    parent =
      from(f in Folder,
        where:
          f.id == parent_as(:up).parent_id and f.vault_id == ^vault_id and is_nil(f.deleted_at),
        limit: 1,
        select: %{
          id: f.id,
          parent_id: f.parent_id,
          dek_version: f.dek_version,
          ct: f.name_ciphertext,
          nonce: f.name_nonce,
          cascaded: f.notes_cascaded,
          seq: f.seq
        }
      )

    up =
      from(t in "folder_up",
        as: :up,
        inner_lateral_join: f in subquery(parent),
        on: true,
        select: %{
          id: f.id,
          parent_id: f.parent_id,
          dek_version: f.dek_version,
          ct: f.ct,
          nonce: f.nonce,
          cascaded: f.cascaded,
          seq: f.seq
        }
      )

    from(t in "folder_up",
      select: %{
        id: type(t.id, Ecto.UUID),
        parent_id: type(t.parent_id, Ecto.UUID),
        dek_version: t.dek_version,
        ct: t.ct,
        nonce: t.nonce,
        cascaded: t.cascaded,
        seq: t.seq
      }
    )
    |> recursive_ctes(true)
    |> with_cte("folder_up", as: ^union(leaf, ^up))
    |> then(&Keyword.get(opts, :repo, Repo).all(&1))
  end

  @doc """
  `%{id => full path}` for `ids` from `chain_rows/3`'s `rows`: one batch
  decrypt of their names, then each chain joined up to the root. An id whose
  chain is broken (a dead or missing ancestor), cyclic, or will not open is
  absent. CPU only.
  """
  @spec chain_paths(binary(), [map()], [Ecto.UUID.t()]) :: %{Ecto.UUID.t() => String.t()}
  def chain_paths(dek, rows, ids),
    do: Map.new(chain_info(dek, rows, ids), fn {id, {path, _}} -> {id, path} end)

  @doc """
  `chain_paths/3` with, per id, whether its chain holds a folder renamed
  without a cascade: `%{id => {full path, moved?}}`. One batch decrypt.
  """
  @spec chain_info(binary(), [map()], [Ecto.UUID.t()]) ::
          %{Ecto.UUID.t() => {String.t(), boolean()}}
  def chain_info(dek, rows, ids), do: paths_of(dek, rows, ids, fn _moved? -> true end, & &1)

  @doc """
  `chain_paths/3` for only the ids whose chain holds a folder renamed
  without a cascade (`notes_cascaded = false`): the notes under such a
  folder still carry their old stored path.
  """
  @spec moved_paths(binary(), [map()], [Ecto.UUID.t()]) :: %{Ecto.UUID.t() => String.t()}
  def moved_paths(dek, rows, ids),
    do: paths_of(dek, rows, ids, & &1, fn {path, _moved?} -> path end)

  @doc """
  `%{id => seq}` for the `ids` (folder ids) whose chain in `chain_rows/3`'s
  `rows` holds a folder moved without a cascade: the highest such folder's
  seq, the last time a move changed where the folder's notes are shown.
  CPU only.
  """
  @spec moved_seqs([map()], [Ecto.UUID.t()]) :: %{Ecto.UUID.t() => integer()}
  def moved_seqs(rows, ids) do
    by_id = Map.new(rows, &{&1.id, &1})

    for id <- ids,
        seq = chain_seq(by_id, id, nil, 0),
        seq != nil,
        into: %{},
        do: {id, seq}
  end

  defp chain_seq(_by_id, _id, acc, depth) when depth > @max_depth, do: acc

  defp chain_seq(by_id, id, acc, depth) do
    case by_id do
      %{^id => row} ->
        acc =
          if Map.get(row, :cascaded) == false and is_integer(Map.get(row, :seq)),
            do: max(acc || 0, row.seq),
            else: acc

        if row.parent_id, do: chain_seq(by_id, row.parent_id, acc, depth + 1), else: acc

      _ ->
        acc
    end
  end

  # `%{id => value.({path, moved?})}` for the ids `keep?.(moved?)` keeps.
  defp paths_of(_dek, [], _ids, _keep?, _value), do: %{}
  # No name is opened for nothing: `rows` may be the whole vault's.
  defp paths_of(_dek, _rows, [], _keep?, _value), do: %{}

  defp paths_of(dek, rows, ids, keep?, value) do
    named =
      for {r, {:ok, name}} <- Enum.zip(rows, decrypt_names(dek, rows)),
          into: %{},
          do: {r.id, {r.parent_id, name, Map.get(r, :cascaded, true) == false}}

    {found, _memo} =
      Enum.reduce(ids, {%{}, %{}}, fn id, {found, memo} ->
        case chain_path(named, id, memo, 0) do
          {{path, moved?, _}, memo} ->
            {if(keep?.(moved?), do: Map.put(found, id, value.({path, moved?})), else: found),
             memo}

          nil ->
            {found, memo}
        end
      end)

    found
  end

  # `{{path, moved?, links above}, memo}` for `id`: its parent's answer plus
  # one name, so a folder shared by many chains is joined once. `moved?`: a
  # folder on the chain was moved without a cascade. nil when a link is missing
  # or the chain outruns `@max_depth` (a cycle never reaches the root); never
  # memoized, since a chain cut by its start says nothing of the links above.
  defp chain_path(_named, _id, _memo, depth) when depth > @max_depth, do: nil

  defp chain_path(named, id, memo, depth) do
    case {memo, named} do
      {%{^id => {_, _, above} = hit}, _} ->
        if depth + above <= @max_depth, do: {hit, memo}

      {_, %{^id => {nil, name, moved?}}} ->
        remember(memo, id, {name, moved?, 0})

      {_, %{^id => {parent, name, moved?}}} ->
        with {{path, above_moved?, above}, memo} <- chain_path(named, parent, memo, depth + 1),
             do: remember(memo, id, {path <> "/" <> name, moved? or above_moved?, above + 1})

      _ ->
        nil
    end
  end

  defp remember(memo, id, answer), do: {answer, Map.put(memo, id, answer)}

  @doc """
  Every live folder row of `vault_id`, names still encrypted: what
  `decrypt_tree/2` takes. O(folders). Not the root row (`root_id/1`): it
  is no folder a listing shows. Runs inside the caller's
  tenant transaction; decrypt outside it.

  `user_id` bound and run unnamed, as `explicit_rows/3`: with only the
  policy's tenant, or on a generic plan, it reads `folders_user`, every
  folder of every vault of the user.
  """
  @spec live_rows(Ecto.UUID.t(), Ecto.UUID.t()) :: [map()]
  def live_rows(user_id, vault_id) do
    from(f in scoped(user_id, vault_id),
      where: is_nil(f.deleted_at) and f.id != ^root_id(vault_id),
      select: %{
        id: f.id,
        parent_id: f.parent_id,
        dek_version: f.dek_version,
        ct: f.name_ciphertext,
        nonce: f.name_nonce
      }
    )
    |> Repo.all(prepare: :unnamed)
  end

  @doc """
  Composable tenant-scope query: the `folders` rows of `user_id` in
  `vault_id`, as `Engram.Notes.scoped/2` is for notes. A bound `user_id`
  (not only the RLS policy's) lets the planner cost this tenant's real
  size (docs/context/notes-generic-plan-mis-pick.md, third instance).
  """
  @spec scoped(Ecto.UUID.t(), Ecto.UUID.t()) :: Ecto.Query.t()
  def scoped(user_id, vault_id),
    do: from(f in Folder, where: f.user_id == ^user_id and f.vault_id == ^vault_id)

  @doc """
  Whether folder listings read explicit folders from `folders.explicit`
  instead of the `kind = 'folder'` marker rows (S6 step 4, Engram#2523):
  once the flag equals the markers. `FolderTable`'s marker step SETS it for
  every live marker (every marker writer has set it since the folders table
  shipped), and the reconcile (the `ExplicitFolderReconcile` ledger until
  release I, then boot migration 20261125100100) CLEARS it on every row no
  live marker names. Until `FolderTable` is done (a self-host that skipped
  releases) the markers are read.

  Read from the ledger rows, cached a minute per node (`:explicit_folders`),
  so an open ledger costs one read a minute, not one a call, and a reopened
  one is honoured within the minute. `:explicit_folders_ledger` `:done` is
  the test suite's stand-in for prod's closed ledgers (`config/test.exs`).
  """
  @spec explicit_reads?() :: boolean()
  def explicit_reads? do
    Engram.ServiceConfig.get(:explicit_folders_ledger, :read) == :done or
      Engram.Cache.fetch(:explicit_folders, :done, fn ->
        Enum.all?(gate_ledgers(), fn m ->
          Engram.DataMigrations.completed_at(m.name(), m.version()) != nil
        end)
      end)
  end

  # The marker stop's floor is reached (no rollback target writes markers
  # without the flag reads): folders the stop created have no marker to fall
  # back to, so only `FolderTable` gates.
  defp gate_ledgers, do: [FolderTable]

  @doc """
  The live explicit folder rows of `vault_id` (all of them, or only those
  among `ids`) and their parent chains: `{ids, chain_rows}`, what
  `chain_paths/3` takes. Two statements: the explicit rows on
  `folders_explicit_vault_live` (or the primary key, given `ids`), then
  `chain_rows/3`. O(explicit folders x depth). Runs inside the caller's
  tenant transaction; decrypt outside it.

  `user_id` is bound and the statement runs unnamed, as `ids_by_path/3`:
  with only the policy's tenant, a plan costs an average tenant and reads
  `folders_user`, every folder of the tenant
  (docs/context/notes-generic-plan-mis-pick.md, third instance).
  """
  @spec explicit_rows(Ecto.UUID.t(), Ecto.UUID.t(), [Ecto.UUID.t()] | :all) ::
          {[Ecto.UUID.t()], [map()]}
  def explicit_rows(user_id, vault_id, ids \\ :all)
  def explicit_rows(_user_id, _vault_id, []), do: {[], []}

  def explicit_rows(user_id, vault_id, ids) do
    query =
      from(f in scoped(user_id, vault_id),
        where: f.explicit and is_nil(f.deleted_at),
        select: f.id
      )

    query = if ids == :all, do: query, else: where(query, [f], f.id in ^ids)
    found = Repo.all(query, prepare: :unnamed)
    {found, chain_rows(vault_id, found)}
  end

  @doc """
  `live_rows/2` with names decrypted and each row's full `path`, as
  `[%{id, parent_id, name, path}]`, parents before children. A row whose name
  or ancestor chain does not open (a dead or missing parent, a cycle) is
  left out: it has no place to show, and the FolderTable heal repairs it.
  """
  @spec decrypt_tree(binary(), [map()]) :: [map()]
  def decrypt_tree(dek, rows) do
    named =
      for {r, {:ok, name}} <- Enum.zip(rows, decrypt_names(dek, rows)),
          do: %{id: r.id, parent_id: r.parent_id, name: name}

    # Depth-first from the root, so a row is reached only through live, named
    # parents (preorder: parents first). A cycle never links to the root, so
    # it is never reached. Recursion is as deep as the tree.
    named |> Enum.group_by(& &1.parent_id) |> place(nil, "", []) |> Enum.reverse()
  end

  # `live_rows/2`'s names in one native call (`Envelope.decrypt_many/3`, the
  # batch the manifest's paths use), `{:ok, name} | :error` per row. The batch
  # is all-or-nothing, so a row that will not open sends the page through the
  # per-row decrypt, which skips just that row.
  defp decrypt_names(dek, rows) do
    bound = Crypto.row_version_aad_bound()

    fields =
      Enum.map(rows, fn r ->
        {Ecto.UUID.dump!(r.id), is_integer(r.dek_version) and r.dek_version >= bound, r.ct,
         r.nonce}
      end)

    case Envelope.decrypt_many(dek, Crypto.aad_prefix(:folders, :name), fields) do
      {:ok, names} -> Enum.map(names, &{:ok, &1})
      :error -> Enum.map(rows, &decrypt_name(dek, &1.id, &1.dek_version, &1.ct, &1.nonce))
    end
  end

  # Prepends (the caller reverses), so a folder's row is copied once, not once
  # per level above it.
  defp place(children, parent, prefix, acc) do
    children
    |> Map.get(parent, [])
    |> Enum.reduce(acc, fn kid, acc ->
      path = prefix <> kid.name
      place(children, kid.id, path <> "/", [Map.put(kid, :path, path) | acc])
    end)
  end

  # The recursive walk from `roots` (a query of `%{id, depth}`) down the live
  # folders of `vault_id`: the CTE pieces, for `subtree_query/2` and
  # `descendant_ids/3` to select from.
  # `dead?`: dead rows too (the moved-folder feed's dead notes, which keep
  # their folder reference after a folder delete).
  #
  # `user_id`: the tenant bound in the query, so the planner sees this
  # tenant's real folder count instead of an average tenant's, at which a
  # tenant-led `folders_user` scan per level ties with the parent probe
  # (`MovedFolderFeedPlanTest`; the same trap as `chain_reads_test`).
  defp walk_down(vault_id, roots, dead? \\ false, user_id \\ nil) do
    walk =
      from(f in Folder,
        join: t in "folder_subtree",
        on: f.parent_id == t.id,
        where: f.vault_id == ^vault_id and t.depth < @max_depth,
        select: %{id: f.id, depth: fragment("? + 1", t.depth)}
      )

    walk = if dead?, do: walk, else: where(walk, [f], is_nil(f.deleted_at))
    walk = if user_id, do: where(walk, [f], f.user_id == ^user_id), else: walk

    union_all(roots, ^walk)
  end

  defp subtree_query(_vault_id, []), do: from(f in Folder, where: false)

  defp subtree_query(vault_id, root_ids) do
    roots =
      from(f in Folder,
        where: f.vault_id == ^vault_id and f.id in ^root_ids and is_nil(f.deleted_at),
        select: %{id: f.id, depth: fragment("0")}
      )

    from(f in Folder,
      join: t in "folder_subtree",
      on: f.id == t.id,
      order_by: [asc: t.depth, asc: f.id]
    )
    |> recursive_ctes(true)
    |> with_cte("folder_subtree", as: ^walk_down(vault_id, roots))
  end

  @doc """
  The ids of the live folder `root_id` and every live descendant, each once,
  shallowest first, at most `limit` of them (the caller passes its cap plus
  one to learn the subtree is over it). A cycle in `parent_id` is walked to
  the depth cap and its repeats collapsed (a folder is in the subtree once),
  so a cycle is never mistaken for a large subtree. A missing or deleted root
  gives `[]`. Runs inside the caller's tenant transaction. The cap bounds the
  answer, not the walk: Postgres still visits the whole subtree.
  """
  @spec descendant_ids(Ecto.UUID.t(), Ecto.UUID.t(), pos_integer(), keyword()) :: [
          Ecto.UUID.t()
        ]
  def descendant_ids(vault_id, root_id, limit, opts \\ []) do
    dead? = Keyword.get(opts, :dead, false)

    roots =
      from(f in Folder,
        where: f.vault_id == ^vault_id and f.id == ^root_id,
        select: %{id: f.id, depth: fragment("0")}
      )

    roots = if dead?, do: roots, else: where(roots, [f], is_nil(f.deleted_at))
    user_id = opts[:user_id]
    roots = if user_id, do: where(roots, [f], f.user_id == ^user_id), else: roots

    from(t in "folder_subtree",
      group_by: t.id,
      order_by: [asc: min(t.depth), asc: t.id],
      limit: ^limit,
      select: type(t.id, Ecto.UUID)
    )
    |> recursive_ctes(true)
    |> with_cte("folder_subtree", as: ^walk_down(vault_id, roots, dead?, user_id))
    # Unnamed, as `ids_by_path/3`: a generic plan costs an average vault's
    # folders and walks the whole vault each level (`MovedFolderFeedPlanTest`).
    |> Repo.all(prepare: :unnamed)
  end

  @doc """
  The folders of `vault_id` moved without a cascade (S5) at a seq past
  `after_seq` (`inclusive?`: at it too, for a cursor resuming inside that
  folder's rows), as `%{id, seq, updated_at, dead}` in seq order: what the
  moved-folder feed expands (`Engram.Notes.list_moved_changes/4`). Live
  ones only, unless `dead: true` (a folder deleted after its move keeps its
  seq). One range seek on `folders_moved_seq` `(vault_id, seq) WHERE NOT
  notes_cascaded`: only the moved folders past the cursor are read. Runs
  inside the caller's tenant transaction.
  """
  @spec moved_since(Ecto.UUID.t(), integer(), boolean(), keyword()) :: [map()]
  def moved_since(vault_id, after_seq, inclusive?, opts \\ []) do
    past =
      if inclusive?, do: dynamic([f], f.seq >= ^after_seq), else: dynamic([f], f.seq > ^after_seq)

    query =
      from(f in Folder,
        where: f.vault_id == ^vault_id and not f.notes_cascaded and not is_nil(f.seq),
        where: ^past,
        order_by: [asc: f.seq, asc: f.id],
        select: %{id: f.id, seq: f.seq, updated_at: f.updated_at, dead: not is_nil(f.deleted_at)}
      )

    # `dead: true`: also the folders deleted since (their notes died after
    # the move; the moved-folder feed relocates them before their tombstones).
    query = if opts[:dead], do: query, else: where(query, [f], is_nil(f.deleted_at))

    Repo.all(query)
  end

  # ---- rename --------------------------------------------------------------

  @doc """
  Renames the folder row at `old_folder` to `new_folder` (a rename or a move:
  any new parent). Writes ONE folder row (plus `recascade/2`'s moved ones),
  and an S5 move (`uncascaded:`) reads only that row.

  Costs the DESCENDANT FOLDERS, never notes: a note joins its folder by id, so
  the notes under it need no change (their stored paths are rewritten by the
  caller exactly as before, for the previous release). Only the renamed folder
  re-encrypts its name; descendants are not written (found by their chain).

  When a live folder already sits at `new_folder` (a merge), the source rows are
  folded into the target's: a source row whose new place is taken is retired,
  and its explicit flag moves to the occupant. Rows the previous release made
  without a row simply have nothing to rename here; `ensure/4` fills the new
  paths.

  The source rows a merge folds away are retired by `retire_later/2`: at
  the end of the enclosing `with_deferred_retires/1` (every REST and MCP
  folder move, through `Folders.atomic/1`), after the notes AND attachments
  have been re-pointed; at once with no such owner. Retiring before the moves
  would make the `folders_release_refs` trigger NULL every moved row's
  reference and the move write it again: two writes per row (#2468 reviews).
  After them it releases only the stragglers.

  Such a row stays live until then, but gives up its name at once
  (`give_up_name/2`): it holds no place any more. A later row of this merge
  (a/b/b, when a/b merges into a), a later move of the same owner, or a path
  lookup would otherwise land on it and be retired with it (#3442).

  `uncascaded: seq` (S5, `Engram.Folders.WriteStop`): the notes under the
  folder do not move, so the moved row is stamped `notes_cascaded = false`
  at the op's `seq` and readers derive its notes' paths from it. Refused
  with `{:error, :merge}` when a live folder already holds `new_folder`: a
  merge re-points the notes, so only the cascade can do it (the one case
  `Engram.Folders.rename/5` still cascades, release Q2).
  """
  @spec rename(map(), Ecto.UUID.t(), String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def rename(user, vault_id, old_folder, new_folder, opts \\ [])
  def rename(_user, _vault_id, same, same, _opts), do: :ok

  def rename(_user, _vault_id, old_folder, new_folder, _opts)
      when old_folder == "" or new_folder == "",
      do: {:error, :invalid_path}

  def rename(user, vault_id, old_folder, new_folder, opts) do
    with :ok <- check_move(user, vault_id, old_folder, new_folder),
         do: do_rename(user, vault_id, old_folder, new_folder, opts)
  end

  @doc """
  `:ok` when moving `old_folder` to `new_folder` cannot make a folder its own
  ancestor, else `{:error, :invalid_path}`. Checked by path (the new path is the
  old one or inside it) AND by row: the row that would become the new parent
  must not be one of the moving subtree's rows, which a stale path hash could
  otherwise let through. Runs inside the caller's tenant transaction.
  """
  @spec check_move(map(), Ecto.UUID.t(), String.t(), String.t()) ::
          :ok | {:error, :invalid_path}
  def check_move(user, vault_id, old_folder, new_folder) do
    parent_path = parent_path(new_folder)

    cond do
      old_folder == "" or new_folder == "" ->
        {:error, :invalid_path}

      into_own_subtree?(old_folder, new_folder) ->
        {:error, :invalid_path}

      true ->
        # The moving folder's row, and the new parent and every ancestor as
        # the walk finds them (the rows the writer's `resolve_all/2` takes on
        # its way there): one statement, one probe per prefix, O(depth). A
        # walk reaches a row of the moving subtree only through its root, so
        # the root on that chain is the cycle; the subtree is never read.
        moving = ids_at(user, vault_id, [old_folder])
        parents = ids_at(user, vault_id, prefixes(parent_path))
        if Enum.any?(parents, &(&1 in moving)), do: {:error, :invalid_path}, else: :ok
    end
  end

  @doc """
  True when `new_folder` is `old_folder` or inside it: a move that would make a
  folder its own ancestor. Every folder move checks this before touching a row.
  """
  @spec into_own_subtree?(String.t(), String.t()) :: boolean()
  def into_own_subtree?(old_folder, new_folder),
    do: new_folder == old_folder or String.starts_with?(new_folder, old_folder <> "/")

  defp do_rename(user, vault_id, old_folder, new_folder, opts) do
    with {:ok, dek} <- Crypto.get_dek(user),
         {:ok, fk} <- Crypto.dek_filter_key(user) do
      ctx = %{
        user_id: user.id,
        vault_id: vault_id,
        dek: dek,
        fk: fk,
        uncascaded: opts[:uncascaded]
      }

      case rename_rows(user, ctx, old_folder) do
        [] -> :ok
        rows -> move_subtree(ctx, rows, new_folder)
      end
    end
  end

  # The rows a rename reads. An S5 move (`uncascaded:`) needs only the moved
  # row: a merge is refused, `recascade/2` is a no-op and no descendant is
  # written, so it reads one row by the walk, O(1) in the subtree. Otherwise
  # the subtree (a merge folds it; a cascade clears its moved flags).
  defp rename_rows(user, %{uncascaded: seq} = ctx, old_folder)
       when is_integer(seq) do
    case ids_at(user, ctx.vault_id, [old_folder]) do
      [] -> []
      ids -> Repo.all(from(f in Folder, where: f.id in ^ids and is_nil(f.deleted_at)))
    end
  end

  defp rename_rows(user, ctx, old_folder), do: subtree(user, ctx.vault_id, [old_folder])

  defp move_subtree(ctx, [root | _] = rows, new_folder) do
    new_segment = segment(new_folder)
    parent_path = parent_path(new_folder)

    new_parent =
      if parent_path == "", do: nil, else: resolve_all(ctx, %{parent_path => nil})[parent_path]

    new_name_h = name_hmac(ctx.fk, new_segment)

    # Each row's NEW full path, from the decrypted segment names. A name that
    # will not open drops that row and its descendants from the rewrite: the
    # daily FolderTable pass heals them, a corrupt row must not block a rename.
    # Only a merge needs them.
    paths = fn -> chain_names(ctx.dek, rows, %{root.id => new_folder}) end

    case live_child(ctx.vault_id, new_parent, new_name_h) do
      %{id: occupant} when occupant != root.id and is_integer(ctx.uncascaded) ->
        {:error, :merge}

      %{id: occupant} when occupant != root.id ->
        merge_subtree(ctx, rows, paths.(), root.id, occupant, new_parent)

      _ ->
        {ct, nonce} = encrypt_name(ctx.dek, root.id, new_segment)

        from(f in Folder, where: f.id == ^root.id)
        |> Repo.update_all(
          set:
            [
              parent_id: new_parent,
              name_ciphertext: ct,
              name_nonce: nonce,
              dek_version: Crypto.row_version_aad_bound(),
              updated_at: now()
            ] ++ Folder.name_keys(ctx.fk, new_segment, nonce) ++ uncascaded(ctx.uncascaded)
        )

        :ok = put_names(ctx, [{root.id, new_segment}])
        :ok = recascade(ctx, rows)
        stamp_placed(ctx.vault_id, Enum.map(rows, & &1.id))
    end
  end

  # A cascade rewrote every stored path below (its scan reads the subtree by
  # folder id, `Notes.scan_with_drift/3`): no row under it is moved any more,
  # or the moved-folder feed would re-walk it on every page until S6. One
  # statement, only when one of them was moved.
  defp recascade(%{uncascaded: nil} = ctx, rows) do
    case for(%{notes_cascaded: false, id: id} <- rows, do: id) do
      [] ->
        :ok

      ids ->
        _ =
          Repo.update_all(
            from(f in Folder, where: f.vault_id == ^ctx.vault_id and f.id in ^ids),
            set: [notes_cascaded: true]
          )

        :ok
    end
  end

  defp recascade(_ctx, _rows), do: :ok

  # The root row's flag: a cascade clears it (`recascade/2` does the rest of
  # the subtree), an S5 move sets it at the op's seq.
  defp uncascaded(nil), do: [notes_cascaded: true]
  defp uncascaded(seq) when is_integer(seq), do: [notes_cascaded: false, seq: seq]

  # id => full path for `subtree/3`'s `rows` (shallowest first), from `seed`
  # (%{root id => its path}) down: a row's path is its parent's plus its own
  # decrypted name. A row whose chain of names does not open is absent.
  defp chain_names(dek, rows, seed) do
    Enum.reduce(rows, seed, fn row, acc ->
      with nil <- Map.get(acc, row.id),
           parent_path when is_binary(parent_path) <- Map.get(acc, row.parent_id),
           {:ok, name} <-
             decrypt_name(dek, row.id, row.dek_version, row.name_ciphertext, row.name_nonce) do
        Map.put(acc, row.id, parent_path <> "/" <> name)
      else
        _ -> acc
      end
    end)
  end

  # The target of the rename already has a live row: fold each source row into
  # the row that holds its new place, or move it there. The rows that lose
  # their place are retired by `retire_later/2` (see `rename/4`).
  defp merge_subtree(ctx, rows, paths, root_id, occupant, new_parent) do
    {_placed, merged, moved} =
      Enum.reduce(rows, {%{root_id => occupant}, [], []}, fn row, {placed, merged, moved} ->
        case Map.fetch(paths, row.id) do
          :error ->
            {placed, merged, moved}

          {:ok, _path} when row.id == root_id ->
            :ok = give_up_name(ctx, row)
            {placed, [{row, occupant} | merged], moved}

          {:ok, _path} ->
            parent = Map.get(placed, row.parent_id, new_parent)

            case live_child(ctx.vault_id, parent, row.name_hmac) do
              %{id: taken} when taken != row.id ->
                :ok = give_up_name(ctx, row)
                {Map.put(placed, row.id, taken), [{row, taken} | merged], moved}

              _ ->
                from(f in Folder, where: f.id == ^row.id)
                |> Repo.update_all(set: [parent_id: parent, updated_at: now()])

                {Map.put(placed, row.id, row.id), merged, [row.id | moved]}
            end
        end
      end)

    :ok = stamp_placed(ctx.vault_id, moved)
    retire_later(ctx.user_id, Enum.reverse(merged))
  end

  # A merged row's name hash becomes one no folder can have (a segment holds no
  # "/"), unique per row, so its old place is free. `retire/2` puts it back.
  # The encrypted name stays: a reader of the chain still opens it.
  defp give_up_name(ctx, row) do
    {1, _} =
      Repo.update_all(from(f in Folder, where: f.id == ^row.id),
        set: [name_hmac: name_hmac(ctx.fk, "/" <> row.id)]
      )

    :ok
  end

  @retires :engram_folder_retires

  @doc """
  Runs `fun` (returning `{:ok, _}` or `{:error, _}`) as the owner of the
  merge retires `rename/4` queues: on `{:ok, _}` they run last, each in its
  user's tenant block, inside the caller's transaction (a rollback undoes
  them); on an error they are dropped with the rest. Nested calls join the
  outer owner. The `Repo.after_commit/1` pattern, for a step that must stay
  inside the transaction.
  """
  @spec with_deferred_retires((-> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def with_deferred_retires(fun) do
    if Process.get(@retires) do
      fun.()
    else
      Process.put(@retires, [])

      try do
        with {:ok, _} = ok <- fun.() do
          @retires
          |> Process.get()
          |> Enum.reverse()
          |> Enum.each(fn {user_id, merged} ->
            Repo.with_tenant!(user_id, fn -> retire_merged(merged) end)
          end)

          ok
        end
      after
        Process.delete(@retires)
      end
    end
  end

  # Queued for the owner, or retired at once (inside the caller's tenant block).
  defp retire_later(_user_id, []), do: :ok

  defp retire_later(user_id, merged) do
    case Process.get(@retires) do
      nil -> retire_merged(merged)
      queue -> Process.put(@retires, [{user_id, merged} | queue])
    end

    :ok
  end

  defp retire_merged(merged), do: Enum.each(merged, fn {row, keeper} -> retire(row, keeper) end)

  # `row` lost its place to `keeper`: its explicit flag moves over, it is retired.
  # The flag is read from the row NOW, in the same statement, not from the
  # struct queued earlier: in a chained merge (one owner, the second merge's
  # source is the first one's keeper) the first retire sets it after the
  # second was queued. The queue is FIFO, so the flag lands at the end.
  defp retire(row, keeper) do
    explicit = from(s in Folder, where: s.id == ^row.id and s.explicit, select: 1)

    from(f in Folder, where: f.id == ^keeper and not f.explicit and exists(explicit))
    |> Repo.update_all(set: [explicit: true, updated_at: now()])

    # Stamped like a merge restore's (`mark_explicit_stamped/1`): the keeper
    # may have no marker, so the reconcile must never clear it.
    _ = stamp_unseq([keeper])

    # And, once markers stop, with this op's seq, like every row a move places.
    :ok = stamp_placed(row.vault_id, [keeper])

    # Dead, it is out of the live-name index: its own name hash back.
    from(f in Folder, where: f.id == ^row.id)
    |> Repo.update_all(set: [deleted_at: now(), name_hmac: row.name_hmac, updated_at: now()])

    NameTerms.on_folders_deleted([row.id])
  end

  # ---- delete, restore -----------------------------------------------------

  @doc """
  Soft-deletes the live rows at `folders` and every descendant, stamping
  `op_id` (the undo id, nil for a plain delete). Returns how many rows.

  A row that still has a live note or attachment pointing at it, or a live
  folder marker at its path, and every ancestor of such a row, is left alone:
  the delete's content legs commit in their own transactions, so something
  written into the folder in between must not end up attached to a deleted
  row. The next delete of the folder finishes it. Every writer takes the
  vault row lock this takes first, so what it counts is everything committed.

  A marker counts like content (#2466 review, H2): a marker created after
  the delete's scan would otherwise be left live over a deleted row, a folder
  the tree still shows and no later delete or rename can find. Markers carry
  no `folder_ref_id` (the previous release's folder counts would drop an
  empty marker folder that had one), so they are matched by path hash.
  """
  @spec soft_delete(map(), Ecto.UUID.t(), [String.t()], Ecto.UUID.t() | nil, integer() | nil) ::
          non_neg_integer()
  def soft_delete(user, vault_id, folders, op_id, since_seq \\ nil) do
    # The vault row first, like a rename (LOCK ORDER in `Engram.Vaults`): the
    # row updates below take their locks in no fixed order, so two writers
    # that skip this lock can deadlock (40P01).
    _ = Engram.Vaults.lock_seq(vault_id)

    case doomed(user, vault_id, folders, since_seq) do
      [] -> 0
      doomed -> delete_ids(vault_id, doomed, op_id)
    end
  end

  defp delete_ids(_vault_id, [], _op_id), do: 0

  defp delete_ids(vault_id, ids, op_id) do
    # `explicit` is kept: listings read live rows only, and an undo
    # (`restore_op/2`) brings the row back explicit with no marker to
    # re-create it from (S6 step 4, phase 2).
    {n, _} =
      from(f in Folder, where: f.id in ^ids and is_nil(f.deleted_at))
      |> Repo.update_all(set: [deleted_at: now(), delete_op_id: op_id, updated_at: now()])

    :ok = NameTerms.on_folders_deleted(ids)
    # The listings' caches and etags key on the vault seq: an empty
    # explicit folder going away moves no notes row, so move it here.
    if n > 0, do: Engram.Vaults.next_seq!(vault_id)
    n
  end

  @doc """
  Soft-deletes, of the live rows `ids`, those with nothing in them (no live
  note, file, folder or marker) whose path still satisfies `match?`, stamped
  `op_id`. Returns how many. For a subtree too big for `soft_delete/5`'s one
  transaction: the caller sends the deepest rows first, a bounded page per
  transaction. The path is read again under the vault lock, so a folder
  renamed since the caller listed it stays. Runs inside the caller's tenant
  transaction.
  """
  @spec soft_delete_bare(
          Engram.Accounts.User.t(),
          Ecto.UUID.t(),
          [Ecto.UUID.t()],
          Ecto.UUID.t(),
          (String.t() -> boolean())
        ) :: non_neg_integer()
  def soft_delete_bare(user, vault_id, ids, op_id, match?) do
    _ = Engram.Vaults.lock_seq(vault_id)
    {matching, filled} = matching_and_filled(user, vault_id, ids, match?)

    parents =
      from(f in Folder,
        where: f.parent_id in ^ids and is_nil(f.deleted_at),
        distinct: true,
        select: f.parent_id
      )

    held = MapSet.union(filled, MapSet.new(Repo.all(parents)))
    delete_ids(vault_id, Enum.reject(matching, &MapSet.member?(held, &1)), op_id)
  end

  @doc """
  The ids of the live rows `ids` that `soft_delete_bare/5` would keep for what
  is in them: a live note, file or marker. Read only, and not their live
  folders: the caller adds the folders above (`with_ancestors/2`).
  """
  @spec filled(Engram.Accounts.User.t(), Ecto.UUID.t(), [Ecto.UUID.t()]) ::
          MapSet.t(Ecto.UUID.t())
  def filled(user, vault_id, ids),
    do: user |> matching_and_filled(vault_id, ids, fn _path -> true end) |> elem(1)

  # `{those of `ids` whose current path satisfies `match?`, those with a live
  # note, file or marker}`.
  defp matching_and_filled(user, vault_id, ids, match?) do
    dek = Crypto.dek!(user)
    paths = chain_paths(dek, chain_rows(vault_id, ids), ids)
    matching = Map.filter(paths, fn {_id, path} -> match?.(path) end)
    marked = marked_ids(user, vault_id, dek, matching)
    {Map.keys(matching), MapSet.union(marked, live_content_folders(vault_id, ids))}
  end

  # Live notes and files that sit in a folder: what keeps a folder listed.
  defp live_note_refs do
    from(n in Engram.Notes.Note,
      where: n.kind == "note" and is_nil(n.deleted_at) and not is_nil(n.folder_ref_id)
    )
  end

  defp live_file_refs do
    from(a in Engram.Attachments.Attachment,
      where: is_nil(a.deleted_at) and not is_nil(a.folder_ref_id)
    )
  end

  # The ids to delete.
  defp doomed(user, vault_id, folders, since_seq) do
    case subtree_at(user, vault_id, folders) do
      {_at, []} ->
        []

      {at, rows} ->
        ids = Enum.map(rows, & &1.id)
        content = live_content_folders(vault_id, ids)

        parents = Map.new(rows, &{&1.id, &1.parent_id})

        markers = live_marker_folders(user, vault_id, rows, at)
        log_kept_by_marker(user, vault_id, MapSet.size(MapSet.difference(markers, content)))

        marked =
          MapSet.union(markers, under_stamped(rows, parents, explicit_since(ids, since_seq)))

        keep = with_ancestors(MapSet.union(content, marked), parents)

        Enum.reject(ids, &MapSet.member?(keep, &1))
    end
  end

  # Folder ids (among `ids`) that a live note or attachment points at. One index
  # probe a folder (a LATERAL, LIMIT 1): with `= ANY(ids)`, a page of 1,000 ids
  # can plan as a read of the whole vault. Unnamed: a reused generic plan reads
  # the whole vault once per folder (docs/context/notes-generic-plan-mis-pick.md).
  defp live_content_folders(vault_id, ids) do
    for refs <- [live_note_refs(), live_file_refs()],
        id <- Repo.all(holding(refs, vault_id, ids), prepare: :unnamed),
        into: MapSet.new(),
        do: id
  end

  defp holding(refs, vault_id, ids) do
    one =
      from(r in refs,
        where: r.vault_id == ^vault_id and r.folder_ref_id == parent_as(:folder).id,
        limit: 1,
        select: %{one: 1}
      )

    from(f in fragment("SELECT unnest(?::uuid[]) AS id", type(^ids, {:array, Ecto.UUID})),
      as: :folder,
      inner_lateral_join: r in subquery(one),
      on: true,
      select: type(f.id, Ecto.UUID)
    )
  end

  # A marker the delete's own marker leg did not remove (its path did not
  # decrypt, or the membership fence skipped it as moved) keeps its folder:
  # say so, by count only, rather than report a clean delete silently.
  defp log_kept_by_marker(_user, _vault_id, 0), do: :ok

  defp log_kept_by_marker(user, vault_id, count) do
    Logger.warning(
      "folder delete: rows kept for live folder markers",
      Metadata.with_category(:warning, :sync,
        user_id: user.id,
        vault_id: vault_id,
        kept_count: count
      )
    )
  end

  # Folder ids (among `ids`) made explicit after `since_seq`, the vault seq
  # the delete read before its scan (`make_explicit/3` stamps it): a folder
  # created inside the doomed one while its legs ran, which no marker marks
  # once markers stop.
  defp explicit_since(_ids, nil), do: MapSet.new()

  defp explicit_since(ids, since_seq) do
    from(f in Folder,
      where: f.id in ^ids and f.explicit and f.explicit_seq > ^since_seq,
      select: f.id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  # The rows an op stamped since the delete read its seq, and every row of
  # the scanned subtree below one. An uncascaded rename (S5 with #2645's
  # path-hash stop) stamps only the root it moves (`stamp_placed/2`), never
  # the rows under it, and those arrived with it. One map lookup per level
  # of each row's chain, over the rows the scan already read: no extra read.
  defp under_stamped(rows, parents, stamped) do
    if MapSet.size(stamped) == 0,
      do: stamped,
      else:
        for(
          r <- rows,
          stamped_chain?(r.id, parents, stamped, @max_depth),
          into: stamped,
          do: r.id
        )
  end

  defp stamped_chain?(nil, _parents, _stamped, _budget), do: false
  defp stamped_chain?(_id, _parents, _stamped, 0), do: false

  defp stamped_chain?(id, parents, stamped, budget),
    do:
      MapSet.member?(stamped, id) or
        stamped_chain?(Map.get(parents, id), parents, stamped, budget - 1)

  # Folder ids (among `rows`, of the subtree at `paths`) whose path a live
  # folder marker names: each row's current path (`chain_names/3`), hashed
  # the way a marker's `folder_hmac` is. A row whose name will not open is
  # not matched (its content still keeps it).
  defp live_marker_folders(user, vault_id, rows, at) do
    dek = Crypto.dek!(user)
    marked_ids(user, vault_id, dek, chain_names(dek, rows, at))
  end

  # The ids in `paths` (`{id, path}` pairs) whose path a live marker names.
  defp marked_ids(user, vault_id, dek, paths) do
    fk = Crypto.dek_filter_key_from_bytes(dek)
    by_hmac = for {id, path} <- paths, do: {path_hmac(fk, path), id}
    named = Engram.Notes.live_folder_marker_hmacs(user, vault_id, Enum.map(by_hmac, &elem(&1, 0)))
    for {h, id} <- by_hmac, MapSet.member?(named, h), into: MapSet.new(), do: id
  end

  @doc "`set` and every folder above one of it, `parents` being id to parent id."
  @spec with_ancestors(MapSet.t(id), %{id => id | nil}) :: MapSet.t(id) when id: Ecto.UUID.t()
  def with_ancestors(set, parents) do
    Enum.reduce(set, set, fn id, acc -> climb(id, parents, acc, @max_depth) end)
  end

  defp climb(_id, _parents, acc, 0), do: acc

  defp climb(id, parents, acc, budget) do
    case Map.get(parents, id) do
      nil -> acc
      parent -> climb(parent, parents, MapSet.put(acc, parent), budget - 1)
    end
  end

  # Rows one transaction of an undo brings back: a transaction holds its
  # connection for 15 s at most, and a revive writes ~2k rows a second.
  @restore_page 5_000
  # Rows per UPDATE.
  @revive_page 1_000

  @doc """
  Brings back every folder row `soft_delete/5` stamped with `op_id`. Returns
  how many came back.

  A row whose place a live sibling has since taken (the unique live-name index
  would refuse it) stays deleted, and the rows below it are RE-PARENTED to that
  live sibling: the undo merges into what exists, as a rename onto an existing
  folder does. Reviving them under the dead row instead would leave live folders
  that no walk from a live parent reaches, so a later delete, rename or move
  of the folder would miss their content. Rows arrive shallowest first, so a
  parent's outcome is known when its children are placed. A top row of the op
  whose own parent is no longer live stays deleted, with its subtree.

  One transaction per `@restore_page` rows, so an op of any size comes back;
  one cut short is finished by running it again (a row that is back no longer
  carries the op, and the rows below it find it live).
  """
  @spec restore_op(map(), Ecto.UUID.t(), Ecto.UUID.t()) :: non_neg_integer()
  def restore_op(user, vault_id, op_id),
    do: user |> restore_op_explicit(vault_id, op_id) |> elem(0)

  @doc """
  `restore_op/3`, also returning the live rows that came back EXPLICIT: the
  op's explicit rows revived in place, and the live siblings an explicit row
  merged into (it stays deleted; its flag moves there). What a caller tells
  peers about (`Engram.Folders.restore_op/3`). Any of these moves the vault
  seq once (an empty explicit folder coming back moves no notes row).
  `after_page` runs after each page but the last, whose rows are back even if
  a later page fails.
  """
  @spec restore_op_explicit(map(), Ecto.UUID.t(), Ecto.UUID.t(), (-> term())) ::
          {non_neg_integer(), [Ecto.UUID.t()]}
  def restore_op_explicit(user, vault_id, op_id, after_page \\ fn -> :ok end),
    do: restore_pages(user, vault_id, op_id, after_page, %{}, {0, []})

  # `placed`: every row handled so far, to where it went (`:skip`: nowhere).
  defp restore_pages(user, vault_id, op_id, after_page, placed, {n, explicit}) do
    {placed, page_n, page_explicit, more?} =
      Repo.with_tenant!(user.id, fn -> restore_page(user.id, vault_id, op_id, placed) end)

    acc = {n + page_n, Enum.uniq(page_explicit ++ explicit)}

    if more? do
      _ = after_page.()
      restore_pages(user, vault_id, op_id, after_page, placed, acc)
    else
      acc
    end
  end

  defp restore_page(user_id, vault_id, op_id, placed) do
    _ = Engram.Vaults.lock_seq(vault_id)

    rows =
      from(f in Folder,
        where: f.vault_id == ^vault_id and f.delete_op_id == ^op_id and not is_nil(f.deleted_at),
        select: %{id: f.id, parent_id: f.parent_id, name_hmac: f.name_hmac, explicit: f.explicit}
      )
      |> Repo.all()
      |> Enum.reject(&Map.has_key?(placed, &1.id))

    by_id = Map.new(rows, &{&1.id, &1})

    {page, rest} =
      rows
      |> Enum.map(&{depth(&1, by_id, @max_depth), &1})
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.split(@restore_page)

    # A parent from before this page: only while it is still live.
    parents = for {_, %{parent_id: p}} <- page, p && !by_id[p], uniq: true, do: p
    targets = Map.new(parents, &{&1, Map.get(placed, &1, &1)})
    live = targets |> Map.values() |> live_ids()
    known = Map.new(targets, fn {p, to} -> {p, if(to in live, do: to, else: :skip)} end)

    {moves, placed_now, _taken} =
      page
      |> Enum.chunk_by(&elem(&1, 0))
      |> Enum.reduce({[], known, %{}}, fn level, {moves, placed, taken} ->
        {found, taken} =
          place_level(user_id, vault_id, Enum.map(level, &elem(&1, 1)), placed, taken)

        {found ++ moves,
         Map.merge(
           placed,
           Map.new(found, fn {row, how, to} ->
             {row.id, if(how == :revive, do: row.id, else: to)}
           end)
         ), taken}
      end)

    # An explicit row that merges into a live sibling makes it explicit (the
    # flag a marker re-create gave it before markers stopped).
    targets = for {%{explicit: true}, :merge, into} <- moves, uniq: true, do: into
    marked = mark_explicit_stamped(targets)
    n = write_revived(for {row, :revive, parent} <- moves, do: {row.id, parent})
    if n > 0 or marked > 0, do: Engram.Vaults.next_seq!(vault_id)

    explicit =
      Enum.uniq(targets ++ for({%{explicit: true} = row, :revive, _} <- moves, do: row.id))

    :ok = stamp_placed(vault_id, explicit)
    done = Map.new(moves, fn {row, _, _} -> {row.id, placed_now[row.id]} end)
    {Map.merge(placed, done), n, explicit, rest != []}
  end

  # The explicit rows among `ids` that a rename, move or undo just placed,
  # stamped with the vault seq the op bumped in this transaction (every
  # caller does, under the seq lock), as `make_explicit/3` stamps a create:
  # `soft_delete/5`'s fence then keeps one placed inside a folder whose
  # delete read its seq before, as the marker the op re-wrote kept it.
  # Only once markers stop: before, that marker keeps it, and a stamp would
  # hide the row from `ExplicitFolderReconcile` across a rollback.
  defp stamp_placed(_vault_id, []), do: :ok

  defp stamp_placed(vault_id, ids) do
    if Engram.Folders.MarkerStop.on?() do
      seq = Engram.Vaults.raw_current_seq(vault_id)

      ids
      |> Enum.chunk_every(@revive_page)
      |> Enum.each(fn page ->
        from(f in Folder, where: f.id in ^page and f.explicit)
        |> Repo.update_all(set: [explicit_seq: seq])
      end)
    end

    :ok
  end

  # The flag a merge moves onto a live row, stamped (`explicit_seq` 0 unless
  # set) so `ExplicitFolderReconcile` never clears it: the row has no marker.
  # 0 never passes `soft_delete/5`'s guard, which is for creates. Returns how
  # many rows changed.
  defp mark_explicit_stamped([]), do: 0

  defp mark_explicit_stamped(ids) do
    {n, _} =
      from(f in Folder, where: f.id in ^ids and not f.explicit)
      |> Repo.update_all(set: [explicit: true, updated_at: now()])

    _ = stamp_unseq(ids)
    n
  end

  # `explicit_seq` 0 on the explicit rows of `ids` that have none, so release
  # I's `ExplicitFolderReconcile` never clears them; 0 never passes
  # `soft_delete/5`'s guard, so to J it is the same as no stamp.
  defp stamp_unseq([]), do: 0

  defp stamp_unseq(ids) do
    {n, _} =
      from(f in Folder, where: f.id in ^ids and f.explicit and is_nil(f.explicit_seq))
      |> Repo.update_all(set: [explicit_seq: 0])

    n
  end

  defp depth(_row, _by_id, 0), do: 0

  defp depth(row, by_id, budget) do
    case Map.get(by_id, row.parent_id) do
      nil -> 0
      parent -> 1 + depth(parent, by_id, budget - 1)
    end
  end

  # Where each deleted row of one depth goes, as `{row, how, to}`: `:skip`
  # (its parent did not come back), `:merge` (the live row `to` holds its
  # place) or `:revive` (under `to`).
  defp place_level(user_id, vault_id, rows, placed, taken) do
    {skipped, rows} =
      rows
      |> Enum.map(&{&1, &1.parent_id && Map.fetch!(placed, &1.parent_id)})
      |> Enum.split_with(&match?({_, :skip}, &1))

    # Places this page already gave out count too: one op can hold two rows of
    # one name (deleted, made again, deleted by a later walk).
    taken =
      user_id
      |> live_children(vault_id, for({row, parent} <- rows, do: {parent, row.name_hmac}))
      |> Map.merge(taken)

    {found, taken} =
      Enum.map_reduce(rows, taken, fn {row, parent}, taken ->
        key = {parent, row.name_hmac}

        case taken[key] do
          nil -> {{row, :revive, parent}, Map.put(taken, key, row.id)}
          id -> {{row, :merge, id}, taken}
        end
      end)

    {Enum.map(skipped, fn {row, _} -> {row, :skip, :skip} end) ++ found, taken}
  end

  # `live_child/3` for many `{parent_id, name_hmac}` keys: `%{key => id}`. One
  # index probe per key (LATERAL), never a join over the tenant's folders; the
  # bound tenant and the unnamed send are `WalkSql.walk_many/0`'s.
  defp live_children(user_id, vault_id, keys) do
    for page <- Enum.chunk_every(keys, @revive_page),
        {parent, names} <- Enum.group_by(page, &(elem(&1, 0) == nil)),
        found <- live_children_page(user_id, vault_id, names, parent),
        into: %{},
        do: found
  end

  defp live_children_page(user_id, vault_id, keys, root?) do
    {parents, names} = Enum.unzip(keys)

    child =
      from(f in Folder,
        where: f.user_id == ^user_id and f.vault_id == ^vault_id and is_nil(f.deleted_at),
        limit: 1
      )

    child =
      if root?,
        do: where(child, [f], is_nil(f.parent_id) and f.name_hmac == parent_as(:key).name),
        else:
          where(
            child,
            [f],
            f.parent_id == parent_as(:key).parent and f.name_hmac == parent_as(:key).name
          )

    from(
      k in fragment(
        "SELECT * FROM unnest(?::uuid[], ?::bytea[]) AS t(parent, name)",
        type(^parents, {:array, Ecto.UUID}),
        type(^names, {:array, :binary})
      ),
      as: :key,
      inner_lateral_join: f in subquery(select(child, [f], %{id: f.id})),
      on: true,
      select: {{type(k.parent, Ecto.UUID), type(k.name, :binary)}, f.id}
    )
    |> Repo.all(prepare: :unnamed)
  end

  defp live_ids(ids) do
    for page <- Enum.chunk_every(Enum.uniq(ids) -- [:skip], @revive_page),
        id <-
          Repo.all(from(f in Folder, where: f.id in ^page and is_nil(f.deleted_at), select: f.id)),
        into: MapSet.new(),
        do: id
  end

  defp write_revived(revive) do
    revive
    |> Enum.chunk_every(@revive_page)
    |> Enum.reduce(0, fn page, n -> n + write_revived_page(page) end)
  end

  defp write_revived_page(revive) do
    {ids, parents} = Enum.unzip(revive)

    {n, _} =
      from(f in Folder,
        join:
          v in fragment(
            "SELECT * FROM unnest(?::uuid[], ?::uuid[]) AS t(id, parent_id)",
            type(^ids, {:array, Ecto.UUID}),
            type(^parents, {:array, Ecto.UUID})
          ),
        on: f.id == field(v, :id),
        update: [
          set: [
            deleted_at: nil,
            delete_op_id: nil,
            parent_id: field(v, :parent_id),
            # Stamped in the same write (see `stamp_unseq/1`): the marker leg
            # of a restore runs later and may fail.
            explicit_seq:
              fragment(
                "CASE WHEN ? THEN COALESCE(?, 0) ELSE ? END",
                f.explicit,
                f.explicit_seq,
                f.explicit_seq
              ),
            updated_at: ^now()
          ]
        ]
      )
      |> Repo.update_all([])

    n
  end

  @doc """
  Moves the live EXPLICIT folder row at `old` (and its subtree) to `new` when
  no note or marker under it carried the move: an empty folder made on
  purpose (S6 step 4). `{:ok, 1}` when it moved, after bumping the vault seq
  (vault row first, every writer's lock order); `{:ok, 0}`, touching nothing,
  when the row is missing or not explicit; `{:error, :conflict}` when a live
  folder already holds `new` (a rename onto an occupied path). Runs inside
  the caller's tenant transaction, under its folder claims.

  `{:error, :claims_stale}` when the folder is no longer bare once the vault
  row is held: the caller's scan found nothing under it, but a note written
  since points into its subtree (attachments are moved by the caller's
  attachment leg). Every note writer takes the vault row before it writes
  (the seq lock), so
  under that lock the check sees every one committed, and none can land
  until this transaction ends. The caller's claim loop
  (`Notes.with_folder_claims/4`) then re-plans the op from a fresh scan,
  which moves the folder row with that content: no note is left at the old
  path.
  """
  @spec move_bare_explicit(map(), Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, 0 | 1} | {:error, term()}
  def move_bare_explicit(user, vault_id, old, new) do
    case explicit_id(user, vault_id, old) do
      nil ->
        {:ok, 0}

      _id ->
        _ = Engram.Vaults.next_seq!(vault_id)

        if bare?(user, vault_id, old),
          do: rename_bare(user, vault_id, old, new),
          else: {:error, :claims_stale}
    end
  end

  defp rename_bare(user, vault_id, old, new) do
    case rename(user, vault_id, old, new) do
      :ok -> {:ok, 1}
      {:error, :merge} -> {:error, :conflict}
      {:error, _} = err -> err
    end
  end

  # No live NOTE points into the subtree at `folder`. Attachments are not
  # checked: the rename's attachment leg moves them (`Folders.rename/5`), so an
  # explicit folder of images alone still moves as a bare row. (#2639 review:
  # counting them made such a rename re-plan until it gave up.)
  defp bare?(user, vault_id, folder) do
    ids = for r <- subtree(user, vault_id, [folder]), do: r.id

    not Repo.exists?(
      from(n in Engram.Notes.Note,
        where: n.kind == "note" and n.folder_ref_id in ^ids and is_nil(n.deleted_at)
      )
    )
  end

  @doc """
  Makes `folders` explicit on their rows alone, with no marker row
  (`Engram.Folders.MarkerStop`), creating missing rows and ancestors.
  Returns `%{folder => id}` for the folders this call made explicit (none
  for those that already were). Takes the vault seq lock (lock order: the
  vault row before folder rows) only when something changes, bumps the seq
  once (the listings' caches and etags key on it) and stamps it in
  `explicit_seq` (`soft_delete/5`'s guard). O(folders x depth). Runs inside
  the caller's tenant transaction.

  `cap` (nil: none) bounds the vault's live folders (`split_fitting/4`).
  The second element names the folders it refused, in the order given; one
  that is there already never is. Decided under the lock, so racing creates
  cannot pass it together.
  """
  @spec make_explicit(map(), Ecto.UUID.t(), [String.t()], non_neg_integer() | nil) ::
          {%{String.t() => Ecto.UUID.t()}, [String.t()]}
  def make_explicit(user, vault_id, folders, cap \\ nil) do
    new = not_explicit(user, vault_id, folders)

    # Full already: refused without the vault's write lock, which a client
    # that keeps asking would otherwise take each time.
    if match?({[], _, _}, split_fitting(user, vault_id, new, cap)) do
      {%{}, new}
    else
      seq = Engram.Vaults.next_seq!(vault_id)
      # Again under the lock: a concurrent create may have done some.
      new = not_explicit(user, vault_id, folders)
      {todo, past, _count} = split_fitting(user, vault_id, new, cap)
      :ok = ensure_markers(user, vault_id, Enum.map(todo, &{&1, mint_id()}), false)
      ids = ids_by_path(user, vault_id, todo)

      from(f in Folder, where: f.vault_id == ^vault_id and f.id in ^Map.values(ids))
      |> Repo.update_all(set: [explicit_seq: seq])

      {ids, past}
    end
  end

  @doc """
  The id of the live row at `folder` when it is explicit (made on purpose, the
  job a folder marker did), else nil. Runs inside the caller's tenant
  transaction.
  """
  @spec explicit_id(Engram.Accounts.User.t(), Ecto.UUID.t(), String.t()) :: Ecto.UUID.t() | nil
  def explicit_id(user, vault_id, folder) do
    with %{^folder => id} when is_binary(id) <- ids_by_path(user, vault_id, [folder]),
         true <- Repo.exists?(from(f in Folder, where: f.id == ^id and f.explicit)) do
      id
    else
      _ -> nil
    end
  end

  @doc """
  Clears the explicit flag of the live row at `folder` when it is set, with
  no marker involved: `true` if it was explicit (after bumping the vault seq,
  which the listings' caches and etags key on), `false`, touching nothing,
  if not. The vault row is taken before the folder row, every writer's lock
  order. Runs inside the caller's tenant transaction.
  """
  @spec clear_explicit(Engram.Accounts.User.t(), Ecto.UUID.t(), String.t()) :: boolean()
  def clear_explicit(user, vault_id, folder) do
    case explicit_id(user, vault_id, folder) do
      nil ->
        false

      id ->
        _ = Engram.Vaults.next_seq!(vault_id)

        from(f in Folder, where: f.id == ^id and f.explicit)
        |> Repo.update_all(set: [explicit: false, explicit_seq: nil, updated_at: now()])

        true
    end
  end

  # The folders among `folders` whose live row is missing or not explicit.
  defp not_explicit(user, vault_id, folders) do
    ids = ids_by_path(user, vault_id, folders)

    explicit =
      from(f in Folder,
        where: f.id in ^Enum.reject(Map.values(ids), &is_nil/1) and f.explicit,
        select: f.id
      )
      |> Repo.all()
      |> MapSet.new()

    Enum.reject(folders, &MapSet.member?(explicit, ids[&1]))
  end

  @doc """
  A deleted folder marker no longer makes its folder explicit; the row stays
  for its content. Takes one folder or a list (a cascade's markers).
  """
  @spec unmark_explicit(Engram.Accounts.User.t(), Ecto.UUID.t(), String.t() | [String.t()]) ::
          :ok
  def unmark_explicit(user, vault_id, folder) when is_binary(folder),
    do: unmark_explicit(user, vault_id, [folder])

  def unmark_explicit(_user, _vault_id, []), do: :ok

  def unmark_explicit(user, vault_id, folders) do
    case ids_at(user, vault_id, folders) do
      [] ->
        :ok

      ids ->
        from(f in Folder, where: f.id in ^ids and is_nil(f.deleted_at) and f.explicit)
        |> Repo.update_all(set: [explicit: false, updated_at: now()])

        :ok
    end
  end

  defp mint_id, do: UUIDv7.generate()
  defp now, do: DateTime.utc_now()
end
