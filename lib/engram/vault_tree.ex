defmodule Engram.VaultTree do
  @moduledoc """
  The file tree in bounded reads (spec 2026-12-24-paged-vault-tree). No read
  does work that grows with the vault: each touches at most a page of index rows
  per kind, and any server answers any page (nothing is held between requests).

  * `page/4` walks the vault: folders by id, then notes and attachments in
    change order up to the head seen on the first page.
  * `changes/5` serves what changed past a seq, deletions included.
  * `children/5` serves chosen folders, for a click before the walk got there.

  The client keeps the rows. It takes `head` from its FIRST reply of any kind,
  walks the pages, then asks for changes since that head: a row that changed,
  moved or died meanwhile is in the answer, so pages may be minutes apart and
  from different servers. A page is never wrong for a row it left out: every
  write that changes what the tree shows takes a seq past the head, folder rows
  by trigger (`folders.change_seq`), and with them the files a dead folder
  leaves behind (`folders_release_refs`).

  A `children` reply can arrive after newer changes were applied, and would then
  bring a deleted row back for good. The client drops a reply whose `head` is
  below the seq it has applied changes up to, and asks again.

  Deleted rows are kept (`Engram.Workers.TrashPurge` strips a note and keeps
  its row), so a feed can start at any past seq. A `since` past the head (a
  database restored to an earlier point) answers `reset: true`: walk again.

  A row carries its `parent_id` and `name`; the client builds paths. A row
  whose stored location is not its folder reference plus name yet
  (`Location.derivable?/1`, an attachment reference not current) carries its
  `path` instead of a `name`. An `implied` folder exists for what is in it (its
  row outlives its last file): the client hides it while nothing is. A row that does not decrypt is left out and
  counted in `skipped`, so one bad row cannot keep the rest from loading.

  Results are encoded JSON (`Engram.Native.tree_rows/4`), so no decrypted name
  becomes an Elixir term.
  """

  import Ecto.Query
  import Engram.Pager, only: [keyset_gt: 4, row_gt: 4]

  alias Engram.Attachments.Attachment
  alias Engram.{ConcurrencyGate, Crypto, FileTime, Native, Pager, Repo, ServiceConfig, Vaults}
  alias Engram.Folders.{Folder, Rows}
  alias Engram.Logger.Metadata
  alias Engram.Notes.{Location, Note}
  alias Engram.VaultTree.Gate

  require Logger

  # Payload shape. A client holding rows of another version walks again.
  @version 1
  # Rows a page: 1,000 notes peaked at 2.8 MB (`VaultTreeBudgetTest`).
  @page 500
  @max_children_of 50

  @first "00000000-0000-0000-0000-000000000000"
  @last "ffffffff-ffff-ffff-ffff-ffffffffffff"

  @folder_fields ~w(id vault_id parent_id name_ciphertext name_nonce dek_version explicit
                    deleted_at change_seq)a
  @place_fields ~w(id vault_id folder_ref_id seq deleted_at dek_version name_ciphertext name_nonce
                   name_stamp path_ciphertext path_nonce updated_at)a
  @note_fields [:kind, :created_at | @place_fields]
  @attachment_fields [:folder_ref_stamp, :mime_type, :size_bytes, :mtime_at | @place_fields]

  @type reply ::
          {:ok, iodata()} | {:error, :invalid_cursor | :invalid_ids} | ConcurrencyGate.refusal()

  @doc "Whether clients are told to read the tree in pages (`paged_vault_tree`)."
  @spec enabled?() :: boolean()
  def enabled?, do: ServiceConfig.get(:paged_vault_tree, false) == true

  @doc "Folders one `children/5` call may name."
  def max_children_of, do: @max_children_of

  @doc "The next page of the walk; `cursor` nil starts it. `limit:` rows a page (tests)."
  @spec page(map(), map(), String.t() | nil, keyword()) :: reply()
  def page(user, vault, cursor, opts \\ []) do
    limit = Keyword.get(opts, :limit, @page)
    scope = Pager.scope(:tree_page, user, vault)

    with {:ok, from} <- Pager.decode(scope, cursor) do
      read(:walk, user, vault, fn ->
        {head, at} = from || {Vaults.raw_current_seq(vault.id), {:folders, @first}}
        {rows, next} = walk(user, vault, head, at, limit)
        {rows, %{head: head, next: next && Pager.encode(scope, {head, next})}}
      end)
    end
  end

  @doc """
  Rows changed past `since`, oldest change first; `cursor` continues an
  earlier reply. `next` nil: the client is at `head`.
  """
  @spec changes(map(), map(), non_neg_integer(), String.t() | nil, keyword()) :: reply()
  def changes(user, vault, since, cursor, opts \\ []) do
    limit = Keyword.get(opts, :limit, @page)
    scope = Pager.scope(:tree_changes, user, vault)

    with {:ok, at} <- Pager.decode(scope, cursor) do
      {seq, _id} = from = at || {since, @last}

      read(:walk, user, vault, fn ->
        head = Vaults.raw_current_seq(vault.id)

        if seq > head do
          {[], %{head: head, next: nil, reset: true}}
        else
          {rows, next} = feed([:folders, :notes, :attachments], user, vault, from, head, limit)
          {rows, %{head: head, next: next && Pager.encode(scope, next)}}
        end
      end)
    end
  end

  @doc """
  What sits directly in each of `ids` (nil: the root), paged as one list. An
  id that is not a live folder of this vault has no children here.
  """
  @spec children(map(), map(), [Ecto.UUID.t() | nil], String.t() | nil, keyword()) :: reply()
  def children(user, vault, ids, cursor, opts \\ [])

  def children(_user, _vault, ids, _cursor, _opts)
      when ids == [] or length(ids) > @max_children_of,
      do: {:error, :invalid_ids}

  def children(user, vault, ids, cursor, opts) do
    limit = Keyword.get(opts, :limit, @page)
    ids = ids |> Enum.map(&(&1 || Rows.root_id(vault.id))) |> Enum.uniq() |> Enum.sort()
    scope = Pager.scope({:tree_children, :crypto.hash(:sha256, ids)}, user, vault)

    with {:ok, from} <- Pager.decode(scope, cursor) do
      read(:children, user, vault, fn ->
        head = Vaults.raw_current_seq(vault.id)
        legs = legs(ids, vault)
        {leg, parent, id} = from || {0, @first, @first}
        {rows, next} = fill(Enum.drop(legs, leg), leg, {parent, id}, user, vault, limit, [])
        {rows, %{head: head, next: next && Pager.encode(scope, next)}}
      end)
    end
  end

  # ---- the walk ------------------------------------------------------------

  # A range on the vault, not `=`: Postgres drops a column fixed by `=` from the
  # order, and may then walk the primary key through every newer tenant's rows.
  # `<=` and the row comparison together leave this vault alone.
  defp walk(user, vault, head, {:folders, id}, limit) do
    rows =
      Repo.all(
        from(f in Folder,
          where: f.user_id == ^user.id and f.vault_id <= ^vault.id,
          where: row_gt(f.vault_id, f.id, type(^vault.id, Ecto.UUID), type(^id, Ecto.UUID)),
          order_by: [asc: f.vault_id, asc: f.id],
          limit: ^(limit + 1),
          select: map(f, @folder_fields)
        ),
        prepare: :unnamed
      )

    if length(rows) > limit do
      rows = Enum.take(rows, limit)
      {live(rows), {:folders, List.last(rows).id}}
    else
      # A small vault fits in one reply.
      {files, next} = files(user, vault, head, {0, @last}, limit - length(rows))
      {live(rows) ++ files, next}
    end
  end

  defp walk(user, vault, head, {:files, from}, limit),
    do: files(user, vault, head, from, limit)

  # Notes and attachments in change order: one written after the first page
  # is past `head`, so it is left to `changes/5`.
  defp files(user, vault, head, from, room) do
    {rows, next} = feed([:notes, :attachments], user, vault, from, head, room)
    {live(rows), next && {:files, next}}
  end

  defp live(rows), do: Enum.filter(rows, &is_nil(&1.deleted_at))

  # The first `room` rows of `kinds` past `from` and up to `head`, in
  # `(seq, id)` order, and where to go on (nil: nothing left). A deleted row
  # takes its place in the page, so a page never reads past its size.
  defp feed(kinds, user, vault, from, head, room) do
    # Each kind is read no further than the page the kinds before it left.
    {rows, _to} =
      Enum.reduce(kinds, {[], head}, fn kind, {rows, to} ->
        read =
          Repo.all(feed_query(kind, user, vault, from, to, room + 1), prepare: :unnamed)

        rows = (rows ++ read) |> Enum.sort_by(&{seq(&1), &1.id}) |> Enum.take(room + 1)
        {rows, if(length(rows) > room, do: seq(List.last(rows)), else: to)}
      end)

    page = Enum.take(rows, room)

    next =
      if length(rows) > room do
        case List.last(page) do
          nil -> from
          last -> {seq(last), last.id}
        end
      end

    {page, next}
  end

  defp seq(%{change_seq: seq}), do: seq
  defp seq(row), do: row.seq

  defp feed_query(:folders, user, vault, {seq, id}, head, limit) do
    from(f in Rows.scoped(user.id, vault.id),
      where: keyset_gt(f.change_seq, f.id, seq, id) and f.change_seq <= ^head,
      order_by: [asc: f.change_seq, asc: f.id],
      limit: ^limit,
      select: map(f, @folder_fields)
    )
  end

  defp feed_query(kind, user, vault, {seq, id}, head, limit) do
    from(r in files_of(kind, user, vault),
      where: keyset_gt(r.seq, r.id, seq, id) and r.seq <= ^head,
      order_by: [asc: r.seq, asc: r.id],
      limit: ^limit
    )
    |> select_fields(kind)
  end

  defp files_of(:notes, user, vault),
    do: from(r in Note, where: r.user_id == ^user.id and r.vault_id == ^vault.id)

  defp files_of(:attachments, user, vault),
    do: from(r in Attachment, where: r.user_id == ^user.id and r.vault_id == ^vault.id)

  defp select_fields(query, :folders), do: select(query, [r], map(r, @folder_fields))
  defp select_fields(query, :notes), do: select(query, [r], map(r, @note_fields))
  defp select_fields(query, :attachments), do: select(query, [r], map(r, @attachment_fields))

  # ---- children ------------------------------------------------------------

  # `{kind, parents}` in reply order; parents nil is "no reference", the root
  # of a top-level folder and of an attachment (a live note always has one).
  defp legs(ids, vault) do
    root = Rows.root_id(vault.id)
    root? = root in ids
    below = List.delete(ids, root)

    if(root?, do: [{:folders, nil}], else: []) ++
      [{:folders, below}, {:notes, ids}] ++
      if(root?, do: [{:attachments, nil}], else: []) ++ [{:attachments, ids}]
  end

  defp fill([], _leg, _from, _user, _vault, _room, acc), do: {Enum.concat(Enum.reverse(acc)), nil}

  defp fill([{_kind, []} | legs], leg, _from, user, vault, room, acc),
    do: fill(legs, leg + 1, {@first, @first}, user, vault, room, acc)

  defp fill([{kind, parents} | legs], leg, {parent, id}, user, vault, room, acc) do
    rows =
      Repo.all(leg_query(kind, parents, parent, id, user, vault, room + 1), prepare: :unnamed)

    if length(rows) > room do
      page = Enum.take(rows, room)

      {parent, id} =
        case List.last(page) do
          nil -> {parent, id}
          last -> {parent_of(last) || @first, last.id}
        end

      {Enum.concat(Enum.reverse([page | acc])), {leg, parent, id}}
    else
      fill(legs, leg + 1, {@first, @first}, user, vault, room - length(rows), [rows | acc])
    end
  end

  defp parent_of(%{parent_id: parent}), do: parent
  defp parent_of(row), do: row.folder_ref_id

  defp leg_query(kind, nil, _parent, id, user, vault, limit) do
    column = parent_column(kind)

    # The root's own row has no parent either; it is not a folder to show.
    # Ordered by the NULL column too: Postgres does not see that `IS NULL` fixes
    # it, so by id alone it walks the primary key, every user's rows.
    from(r in live_of(kind, user, vault),
      where: is_nil(field(r, ^column)) and r.id > ^id and r.id != ^Rows.root_id(vault.id),
      order_by: [asc: field(r, ^column), asc: r.id],
      limit: ^limit
    )
    |> select_fields(kind)
  end

  # One index range per folder, so a page reads its own rows whatever sits in
  # the folders after it. A range on the folder for the reason in `walk/5`; it
  # also makes the cursor an index bound, so a page skips the pages before it.
  defp leg_query(kind, parents, parent, id, user, vault, limit) do
    column = parent_column(kind)
    parents = Enum.filter(parents, &(&1 >= parent))

    inside =
      from(r in live_of(kind, user, vault),
        where: field(r, ^column) <= parent_as(:p).id,
        where:
          row_gt(
            field(r, ^column),
            r.id,
            parent_as(:p).id,
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE ? END",
              parent_as(:p).id,
              type(^parent, Ecto.UUID),
              type(^id, Ecto.UUID),
              type(^@first, Ecto.UUID)
            )
          ),
        order_by: [asc: field(r, ^column), asc: r.id],
        limit: ^limit
      )
      |> select_fields(kind)

    from(p in fragment("SELECT unnest(?::uuid[]) AS id", type(^parents, {:array, Ecto.UUID})),
      as: :p,
      inner_lateral_join: r in subquery(inside),
      on: true,
      order_by: [asc: p.id, asc: r.id],
      limit: ^limit,
      select: r
    )
  end

  defp live_of(:folders, user, vault),
    do: from(f in Rows.scoped(user.id, vault.id), where: is_nil(f.deleted_at))

  defp live_of(:notes, user, vault),
    do: from(r in files_of(:notes, user, vault), where: is_nil(r.deleted_at) and r.kind == "note")

  defp live_of(kind, user, vault),
    do: from(r in files_of(kind, user, vault), where: is_nil(r.deleted_at))

  defp parent_column(:folders), do: :parent_id
  defp parent_column(_file), do: :folder_ref_id

  # ---- the reply -----------------------------------------------------------

  # The rows in one snapshot; decrypt and encode after it, holding no
  # connection (#1211). Sorts off: on an average tenant's statistics the
  # planner reads every folder of the user (`folders_user`) and sorts them for
  # one page (`VaultTreePlanTest`).
  defp read(gate, user, vault, fun) do
    Gate.run(gate, vault.id, fn ->
      dek = dek!(user, vault)
      {rows, meta} = Repo.with_tenant_snapshot!(user.id, fn -> Repo.index_order_only(fun) end)
      {:ok, encode(rows, meta, dek, user, vault)}
    end)
  end

  # nil: no key yet, so nothing encrypted to show.
  defp dek!(user, vault) do
    case Crypto.get_dek(user) do
      {:ok, dek} -> dek
      {:error, :no_dek} -> nil
      {:error, reason} -> refuse!(user, vault, reason)
    end
  end

  @doc """
  A key that will not open is a fault, never an empty tree: that would tell
  the user their vault is gone.
  """
  @spec refuse!(map(), map(), term()) :: no_return()
  def refuse!(user, vault, reason) do
    Logger.error(
      "vault tree: DEK unavailable, refusing to render",
      Metadata.with_category(:error, :crypto,
        user_id: user.id,
        vault_id: vault.id,
        reason: Crypto.format_dek_error(reason)
      )
    )

    raise Crypto.DekUnavailableError, reason
  end

  defp encode(rows, meta, dek, user, vault) do
    # The root's own row and folder markers are not shown.
    rows = Enum.reject(rows, &(&1.id == vault.id or Map.get(&1, :kind) == "folder"))
    rows = if dek, do: rows, else: []
    by_kind = Enum.group_by(rows, &kind/1)

    {lists, skipped} =
      Enum.map_reduce([:folders, :notes, :attachments], 0, fn kind, skipped ->
        {json, n} = kind_json(kind, Map.get(by_kind, kind, []), dek)
        {[?,, ?", Atom.to_string(kind), ~s(":[), json, ?]], skipped + n}
      end)

    if skipped > 0 do
      Logger.warning(
        "vault tree: #{skipped} rows did not decrypt",
        Metadata.with_category(:warning, :crypto, user_id: user.id, vault_id: vault.id)
      )
    end

    ["{", members(Map.merge(meta, %{version: @version, skipped: skipped})), lists, "}"]
  end

  # Rows are plain maps of the fields read: a page of structs, every other
  # field nil, holds a quarter more memory.
  defp kind(%{parent_id: _}), do: :folders
  defp kind(%{mime_type: _}), do: :attachments
  defp kind(_note), do: :notes

  defp members(map),
    do: Enum.map_intersperse(map, ?,, fn {k, v} -> [?", Atom.to_string(k), ~s(":), json(v)] end)

  defp json(value), do: Phoenix.json_library().encode_to_iodata!(value)

  defp kind_json(kind, rows, dek) do
    {dead, live} = Enum.split_with(rows, & &1.deleted_at)
    {named, stored} = Enum.split_with(live, &named?/1)
    dead = Enum.map_intersperse(dead, ?,, &~s({"id":"#{&1.id}","deleted":true}))

    {named, a} = open(kind, :name, named, dek)
    {stored, b} = open(kind, :path, stored, dek)

    {[dead, named, stored] |> Enum.reject(&(&1 in ["", []])) |> Enum.intersperse(?,), a + b}
  end

  # Whether the row's place is its folder reference plus its name.
  defp named?(%{parent_id: _}), do: true

  defp named?(%{folder_ref_stamp: _} = row),
    do: row.folder_ref_stamp == row.path_nonce and Location.derivable?(row)

  defp named?(row), do: Location.derivable?(row)

  defp open(_kind, _column, [], _dek), do: {"", 0}

  defp open(kind, column, rows, dek) do
    # A row with neither a name nor a path has nothing to show.
    {rows, empty} = Enum.split_with(rows, &is_binary(field_of(&1, column, :ciphertext)))

    rows =
      for row <- rows do
        {uuid(row.id), row.dek_version >= 2, field_of(row, column, :ciphertext),
         field_of(row, column, :nonce), uuid(Rows.public_ref(parent_of(row), row.vault_id)),
         IO.iodata_to_binary(extra(row))}
      end

    {:ok, json, skipped} =
      Native.tree_rows(dek, Crypto.aad_prefix(kind, column), Atom.to_string(column), rows)

    {json, skipped + length(empty)}
  end

  defp field_of(row, :name, :ciphertext), do: row.name_ciphertext
  defp field_of(row, :name, :nonce), do: row.name_nonce
  defp field_of(row, :path, :ciphertext), do: row.path_ciphertext
  defp field_of(row, :path, :nonce), do: row.path_nonce

  defp uuid(nil), do: nil
  defp uuid(id), do: Ecto.UUID.dump!(id)

  # What the tree shows besides the name, as `/vault/tree` spells it.
  defp extra(%{explicit: true}), do: []
  defp extra(%{parent_id: _}), do: ~s(,"implied":true)

  defp extra(%{created_at: _} = n),
    do: [?,, members(%{created_at: n.created_at, updated_at: n.updated_at})]

  defp extra(%{mime_type: _} = a) do
    [
      ?,,
      members(%{
        mime_type: a.mime_type,
        size_bytes: a.size_bytes,
        mtime: FileTime.mtime(a),
        updated_at: a.updated_at
      })
    ]
  end
end
