defmodule Engram.Fixtures do
  @moduledoc "Convenience helpers for inserting common test fixtures."

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Attachments.Attachment
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Folders.Rows
  alias Engram.Notes.CrdtBridge
  alias Engram.Notes.Location
  alias Engram.Notes.Note
  alias Engram.Notes.NoteBody
  alias Engram.Notes.PathWrites
  alias Engram.Release.NotesPathExpand
  alias Engram.Repo
  alias Engram.Vaults.Vault

  @doc """
  Inserts a user with a provisioned DEK. Accepts optional `dek_version` to
  stamp an explicit version on the row (useful for rotation tests that need
  a specific starting version).
  """
  def user_with_dek_fixture(opts \\ []) do
    user = Engram.Factory.insert(:user)
    {:ok, user_with_dek} = Engram.Crypto.ensure_user_dek(user)

    case Keyword.get(opts, :dek_version) do
      nil ->
        {:ok, user_with_dek}

      v when is_integer(v) ->
        Repo.update_all(
          from(u in User, where: u.id == ^user_with_dek.id),
          [set: [dek_version: v]],
          skip_tenant_check: true
        )

        {:ok, %{user_with_dek | dek_version: v}}
    end
  end

  @doc """
  Inserts a Note row directly with valid Phase B ciphertext + HMAC fields,
  skipping the side effects of `Notes.upsert_note/3` (Oban enqueue,
  broadcast, embed worker). Use this in test setups that previously relied
  on the raw `insert(:note, ...)` factory shortcut and assert specifically
  on enqueued job counts.

  Accepts `path`, `folder`, `tags`, `content`, `title` (and any other Note
  attrs) as keyword/string-keyed map overrides.
  """
  def insert_note!(user, vault, attrs \\ %{}) do
    user = with_dek(user)
    {note_attrs, path, folder, tags} = note_attrs(user, vault, attrs)
    now = DateTime.utc_now()

    {:ok, inserted} =
      Repo.with_tenant(user.id, fn ->
        # DB-enforced NOT NULL (NULL-seq rows vanish from the sync feed) —
        # stamp a real per-vault seq inside the tenant txn (next_seq!'s
        # row-lock contract) unless the caller overrode it.
        note_attrs = Map.put_new(note_attrs, :seq, Engram.Vaults.next_seq!(vault.id))
        # Placed as every app writer places it (`notes_live_folder_ref_check`).
        ref = Map.get_lazy(note_attrs, :folder_ref_id, fn -> folder_ref!(user, vault, folder) end)

        note =
          %Note{}
          |> Note.changeset(note_attrs)
          |> Ecto.Changeset.put_change(:folder_ref_id, ref)
          |> Repo.insert!()

        # As every app writer: the body row in the same transaction, from
        # the values written (the `notes` ciphertext columns are not, R8(b2)).
        _ = NoteBody.put!({note.id, note_attrs})
        note
      end)

    # Splice virtual fields so callers can read note.path / .folder / .tags
    # without re-fetching + decrypting.
    %{inserted | path: path, folder: folder, tags: tags, created_at: now, updated_at: now}
  end

  @doc """
  Many notes of one vault in a few statements, for a test that needs a
  table of thousands: one seq block, one INSERT per 1,000 rows and one
  `NoteBody.put!/2` for all, instead of four or five round trips a note
  (a 1,205-note seed ran past the 60 s test timeout on CI). Each entry is
  either attrs, written as `insert_note!/3` writes them (real ciphertext
  and HMACs), or a built `%Note{}` (`build(:note, ...)`), written as is in
  this vault. Returns the ids, in order.

  A built `%Note{}` with no `folder_ref_id` is placed at the root, or with
  `folders: n`, round-robin across `n` folder rows (`Pad1` to `Padn`), as
  a real vault spreads its notes. Padding all at the root gives
  `folder_ref_id` one value for nearly every row, so a generic
  `folder_ref_id = ANY($n)` is costed as most of the vault and a plan test
  of a folder-reference index turns on cost ties.
  """
  def insert_notes!(user, vault, entries, opts \\ []) do
    user = with_dek(user)
    now = DateTime.utc_now()
    fields = NoteBody.note_fields()
    pad = Keyword.get(opts, :folders)

    rows =
      for {entry, i} <- Enum.with_index(entries) do
        {note, folder} =
          case entry do
            # The factory's seq is a placeholder: the allocator's block
            # below stamps it, as it does an attrs entry without `seq`.
            # Its folder envelope is random bytes: placed at the root or a
            # pad folder.
            %Note{} = note ->
              {%{note | seq: nil}, if(pad, do: "Pad#{rem(i, pad) + 1}", else: "")}

            attrs ->
              {note_attrs, _, folder, _} = note_attrs(user, vault, attrs)

              {%Note{} |> Note.changeset(note_attrs) |> Ecto.Changeset.apply_changes(), folder}
          end

        note
        |> Map.take(fields)
        |> Map.merge(%{user_id: user.id, vault_id: vault.id, created_at: now, updated_at: now})
        |> Map.update!(:id, &(&1 || Engram.Notes.mint_id()))
        # Nil fields left out, as `Repo.insert!/2` leaves out a nil
        # read-after-write column: the column default fills them.
        |> Map.reject(fn {_, v} -> is_nil(v) end)
        |> Map.put(:folder, folder)
      end

    Repo.with_tenant!(user.id, fn ->
      last = Engram.Vaults.next_seq_block!(vault.id, length(rows))
      # Placed as every app writer places them (`notes_live_folder_ref_check`).
      folders = rows |> Enum.map(& &1.folder) |> Enum.uniq()
      {:ok, refs} = Rows.ensure_all(user, vault.id, folders, root: true)

      rows =
        rows
        |> Enum.map(fn row ->
          row |> Map.put_new(:folder_ref_id, refs[row.folder]) |> Map.delete(:folder)
        end)
        |> Enum.with_index(last - length(rows) + 1)
        |> Enum.map(fn {row, seq} -> Map.put_new(row, :seq, seq) end)

      insert_note_rows!(rows)
    end)
  end

  # Note rows with their body fields: `notes`, then one `NoteBody.put!/2`.
  # Returns the ids, in order.
  defp insert_note_rows!(rows) do
    insert_rows!(Note, Enum.map(rows, &NoteBody.notes_row/1))
    _ = NoteBody.put!(Enum.map(rows, &{&1.id, &1}))
    Enum.map(rows, & &1.id)
  end

  # 1,000 rows a statement: a wide table stays under the 65,535 parameters
  # one statement takes.
  defp insert_rows!(schema, rows) do
    for chunk <- Enum.chunk_every(rows, 1000), do: Repo.insert_all(schema, chunk)
    :ok
  end

  @doc """
  `insert_list/3` in a few statements: the rows `insert/2` would write for
  each struct of `build_list(n, factory, attrs)`, of any users and vaults
  (all of one schema, their associations already inserted). Kept as
  `insert/2` leaves them: the factory's own `seq` and random bytes, its
  row order, a timestamp per row, a note's root folder row and body row
  (`Engram.FactoryRepo`). For the filler of a query-plan test, where only
  the number of rows and the spread of their values matter. Returns the
  ids, in order.
  """
  def insert_built!([]), do: []

  def insert_built!([%Note{} | _] = notes) do
    rows = Enum.map(notes, &built_row(&1, NoteBody.note_fields()))
    :ok = rows |> Enum.map(& &1.vault_id) |> Enum.uniq() |> Engram.FactoryRepo.ensure_roots!()

    rows
    |> Enum.map(&Map.put_new(&1, :folder_ref_id, Rows.root_id(&1.vault_id)))
    |> insert_note_rows!()
  end

  def insert_built!([%schema{} | _] = structs) do
    rows = Enum.map(structs, &built_row(&1, schema.__schema__(:fields)))
    :ok = insert_rows!(schema, rows)
    Enum.map(rows, & &1.id)
  end

  # A built struct as `Repo.insert!/2` writes it: the foreign keys of its
  # loaded associations, its autogenerated timestamps, and nil columns left
  # to their column default.
  defp built_row(%schema{} = struct, fields) do
    keys =
      for name <- schema.__schema__(:associations),
          %Ecto.Association.BelongsTo{} = assoc <- [schema.__schema__(:association, name)],
          %{} = owner <- [Map.fetch!(struct, name)],
          Ecto.assoc_loaded?(owner),
          into: %{},
          do: {assoc.owner_key, Map.fetch!(owner, assoc.related_key)}

    stamps =
      for {names, {mod, fun, args}} <- schema.__schema__(:autogenerate),
          value = apply(mod, fun, args),
          name <- names,
          into: %{},
          do: {name, value}

    struct
    |> Map.take(fields)
    |> Map.reject(fn {_, v} -> is_nil(v) end)
    |> then(&Map.merge(stamps, &1))
    |> Map.merge(keys)
  end

  @doc """
  `n` other tenants, each a factory user with one vault, in two statements.
  Returns their built `{user, vault}` structs, for the "many tenants" rows
  of a plan test (`insert_built!/1`).
  """
  def insert_tenants!(n) do
    users = Engram.Factory.build_list(n, :user)
    vaults = Enum.map(users, &Engram.Factory.build(:vault, user: &1))
    _ = insert_built!(users)
    _ = insert_built!(vaults)
    Enum.zip(users, vaults)
  end

  @doc """
  The `notes` rows of `vault` again under `n` other tenants
  (`insert_tenants!/1`), vault after vault in one statement: prod's shape,
  where one vault is a sliver of the table. No body rows. A live copy names
  its own vault's root row (`notes_live_folder_ref_check`), the rest no
  folder row.
  """
  def copy_vault!(vault, n) do
    vaults = for {_, v} <- insert_tenants!(n), do: v.id
    :ok = Engram.FolderRows.insert_placeholder_roots!(vaults)

    %{rows: cols} =
      Repo.query!("""
      SELECT quote_ident(column_name) FROM information_schema.columns
      WHERE table_name = 'notes' AND is_generated = 'NEVER'
        AND column_name NOT IN ('id', 'user_id', 'vault_id', 'folder_ref_id')
      """)

    cols = Enum.map_join(cols, ", ", &hd/1)
    from_cols = String.replace(cols, ~r/(^|, )/, "\\1n.")

    Repo.query!(
      "INSERT INTO notes (id, user_id, vault_id, folder_ref_id, #{cols}) " <>
        "SELECT gen_random_uuid(), v.user_id, v.id, " <>
        "CASE WHEN n.kind = 'note' AND n.deleted_at IS NULL THEN v.id END, #{from_cols} " <>
        "FROM unnest($1::uuid[]) WITH ORDINALITY AS t(id, ord) " <>
        "JOIN vaults v ON v.id = t.id CROSS JOIN notes n " <>
        "WHERE n.vault_id = $2 ORDER BY t.ord, n.ctid",
      [Enum.map(vaults, &Ecto.UUID.dump!/1), Ecto.UUID.dump!(vault.id)]
    )

    :ok
  end

  @doc """
  `n` copies of note `id` in one statement, without `n` writes through the
  app; returns their ids, in id order. `set` overrides columns (a bytea as
  its `\\x` text, as `to_jsonb` writes it). Each copy has a fresh UUIDv7 and
  its own name hashes, as live copies need (`notes_name_live`). It has its
  own `path_hmac` where the source stores a path, or where `set` trashes it
  (the shape CHECK needs one on a tombstone). Its name and path ciphertext
  are the source's, sealed to the source's id. No body rows.
  """
  def clone_note!(id, n, set \\ %{}) do
    # The record is built once a row (LATERAL): `(f(r)).*` calls `f` once
    # for every column. It must name `g` (the hashes do), or Postgres
    # builds one record, with one id, for all `n` copies.
    %{rows: rows} =
      Repo.query!(
        """
        INSERT INTO notes
        SELECT c.* FROM notes r, generate_series(1, $2::int) g,
          LATERAL (SELECT '\\x' || encode(sha256(convert_to(g::text || r.id::text, 'UTF8')), 'hex')) h(hash),
          LATERAL jsonb_populate_record(r,
            jsonb_build_object('id', uuidv7(), 'name_hmac', h.hash, 'name_ci_hmac', h.hash,
              'path_hmac',
              CASE WHEN r.path_hmac IS NOT NULL OR $3::jsonb ->> 'deleted_at' IS NOT NULL
                   THEN h.hash END)
            || $3::jsonb) c
        WHERE r.id = $1
        RETURNING id
        """,
        [Ecto.UUID.dump!(id), n, set]
      )

    rows |> Enum.map(fn [id] -> Ecto.UUID.load!(id) end) |> Enum.sort()
  end

  @doc """
  `n` live copies of attachment `id`, spread over the folder rows `folders`, in
  one statement. Each has a fresh UUIDv7 and its own `path_hmac`, so the live
  unique index holds. Many files over many folders, as in prod: a lookup by
  folder is then not a tie with walking every live file.
  """
  def clone_file!(id, n, folders) do
    Repo.query!(
      """
      INSERT INTO attachments
      SELECT (jsonb_populate_record(r, jsonb_build_object('id', uuidv7(),
               'folder_ref_id', ($3::uuid[])[1 + g % cardinality($3::uuid[])],
               'path_hmac', '\\x' || encode(sha256(convert_to(g::text, 'UTF8')), 'hex')))).*
      FROM attachments r, generate_series(1, $2) g
      WHERE r.id = $1
      """,
      [Ecto.UUID.dump!(id), n, Enum.map(folders, &Ecto.UUID.dump!/1)]
    )

    :ok
  end

  defp with_dek(%{encrypted_dek: nil} = user) do
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    user
  end

  defp with_dek(user), do: user

  defp placed(cs, folder) do
    if Ecto.Changeset.get_field(cs, :kind) == "note" and
         is_nil(Ecto.Changeset.get_field(cs, :folder_ref_id)) do
      user = Repo.get!(User, Ecto.Changeset.get_field(cs, :user_id), skip_tenant_check: true)
      vault = %{id: Ecto.Changeset.get_field(cs, :vault_id)}
      ref = Repo.with_tenant!(user.id, fn -> folder_ref!(user, vault, folder) end)
      Ecto.Changeset.put_change(cs, :folder_ref_id, ref)
    else
      cs
    end
  end

  defp folder_ref!(user, vault, folder) do
    {:ok, id} = Rows.ensure(user, vault.id, folder, root: true)
    id
  end

  # The `notes` columns of a note `insert_note!/3` writes, and its path,
  # folder and tags (virtual on the schema).
  defp note_attrs(user, vault, attrs) do
    attrs = Enum.into(attrs, %{}, fn {k, v} -> {to_string(k), v} end)
    seq = System.unique_integer([:positive, :monotonic])
    path = Map.get(attrs, "path", "test/note-#{seq}.md")
    content = Map.get(attrs, "content", "# Test note content")
    title = Map.get(attrs, "title", "Test note #{seq}")

    folder =
      Map.get(
        attrs,
        "folder",
        path
        |> Path.dirname()
        |> case do
          "." -> ""
          d -> d
        end
      )

    tags = Map.get(attrs, "tags", [])
    mtime = Map.get(attrs, "mtime", 1_000.0)

    {:ok, dek} = Engram.Crypto.get_dek(user)
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
    {:ok, content_key} = Engram.Crypto.dek_content_hash_key(user)
    {path_ct, path_n} = Envelope.encrypt(path, dek)
    {folder_ct, folder_n} = Envelope.encrypt(folder, dek)
    {tags_ct, tags_n} = Envelope.encrypt(:erlang.term_to_binary(tags), dek)
    {content_ct, content_n} = Envelope.encrypt(content, dek)
    {title_ct, title_n} = Envelope.encrypt(title, dek)

    base_attrs = %{
      content_hash:
        Map.get(
          attrs,
          "content_hash",
          Engram.Crypto.hmac_content_hash(content_key, content)
        ),
      mtime: mtime,
      user_id: user.id,
      vault_id: vault.id,
      content_ciphertext: content_ct,
      content_nonce: content_n,
      title_ciphertext: title_ct,
      title_nonce: title_n,
      path_ciphertext: path_ct,
      path_nonce: path_n,
      path_hmac: Engram.Crypto.hmac_field(filter_key, path),
      folder_ciphertext: folder_ct,
      folder_nonce: folder_n,
      folder_hmac: Engram.Crypto.hmac_field(filter_key, folder),
      tags_ciphertext: tags_ct,
      tags_nonce: tags_n,
      tags_hmac: Enum.map(tags, &Engram.Crypto.hmac_field(filter_key, &1)),
      # Links foundation — mirrors what production writers (Task 4) will
      # stamp, so link-resolution tests don't depend on a separate backfill.
      basename_hmac: Engram.Crypto.hmac_field(filter_key, Engram.Links.basename_key(path))
    }

    base_attrs = Map.merge(base_attrs, Map.new(Engram.Links.note_keys()))

    # Pull through any caller-specified overrides for non-Phase-B fields so
    # tests can set embed_hash, version, deleted_at, etc.
    extras =
      attrs
      |> Map.drop(["path", "folder", "tags", "content", "title", "mtime", "content_hash"])
      |> Enum.into(%{}, fn {k, v} -> {String.to_existing_atom(k), v} end)

    {base_attrs |> Map.merge(extras) |> as_writers_store(dek, filter_key, path), path, folder,
     tags}
  end

  # Release N: a live row stores its name, not its path. The writers' own
  # columns, so a fixture row has the shape prod's has.
  defp as_writers_store(attrs, dek, filter_key, path) do
    if attrs[:deleted_at] == nil and PathWrites.stop?() do
      id = attrs[:id] || Engram.Notes.mint_id()
      keyless = Engram.Notes.path_kw(dek, filter_key, id, path, :live)
      attrs |> Map.merge(Map.new(keyless)) |> Map.put(:id, id)
    else
      attrs
    end
  end

  @doc """
  `n` fresh point ids, sorted, for a test whose tie-break asserts on id
  order. Fresh per test: `chunk_points.point_id` is a global primary key, so
  two async tests inserting the same fixed ids in different orders deadlock.
  """
  def sorted_point_ids(n), do: Enum.sort(for _ <- 1..n, do: Ecto.UUID.generate())

  @doc """
  Inserts the `chunk_points` row search keys a Qdrant hit on: `point_id` must be
  the hit's point id (a UUID); a hit with no row is dropped. The vault and
  the display fields come from `note`.

  Without `:text` the row has no text, so search takes the
  hit's text from the payload fallback retrieve (answer it with
  `Engram.QdrantStub.stub_retrieve/2`). With `:text` the note's content
  BECOMES that text and the row holds its chunk's checksum, as indexing
  writes it: search derives the hit's text from the content
  (`Engram.Indexing.display_chunks/3`) and no retrieve runs. A short text is
  one chunk, so only position 0 shows it; a later `:text` on the same note
  replaces the content. `:position` defaults to 0 and is unique per note.
  """
  def insert_chunk!(user, note, point_id, opts \\ []) do
    opts = Keyword.put_new(opts, :path, note.path)
    insert_chunks!(user, note.vault_id, [{note.id, point_id}], opts)
    point_id
  end

  @doc """
  A hit on a MERGED point of `note` (several chunks in one point, as
  indexing stores a note over the per-note cap): the note's content
  becomes `text`, the note holds the fewest rows its chunks regroup into
  (`Engram.Indexing.display_chunks/3`) with the chunk holding `match` over
  `Engram.Parsers.Markdown.max_chunk/0` bytes (so merged), and the returned
  point id is that chunk's row. Raises when no row count merges it, so a
  test built on it never passes on a plain chunk.
  """
  def insert_merged_hit!(user, note, text, match) do
    path = note.path || "note.md"
    n = length(Engram.Parsers.Markdown.parse(text, path))

    {m, pos} =
      Enum.find_value(1..(n - 1)//1, fn m ->
        chunks = Engram.Indexing.display_chunks(text, path, m, nil)

        with true <- map_size(chunks) == m,
             {pos, c} <- Enum.find(chunks, fn {_pos, c} -> String.contains?(c.text, match) end),
             true <- byte_size(c.text) > Engram.Parsers.Markdown.max_chunk() do
          {m, pos}
        else
          _ -> nil
        end
      end) || raise "no row count merges the chunk holding #{inspect(match)}"

    for p <- 0..(m - 1),
        p != pos,
        do: insert_chunk!(user, note, Ecto.UUID.generate(), position: p)

    insert_chunk!(user, note, Ecto.UUID.generate(), position: pos, text: text)
  end

  @doc """
  `insert_chunk!/4` for many `{note_id, point_id}` pairs of one vault, in one
  transaction with bulk inserts. The options apply to every row. Then
  recounts each note's `note_index_state.points` as a real chunk writer
  does, so readers of that count (the bookkeeping drain) see the rows.
  """
  # The vault argument names the pairs' vault; `chunk_points` has no column for it.
  def insert_chunks!(user, _vault_id, pairs, opts \\ []) do
    pos = Keyword.get(opts, :position, 0)

    Repo.with_tenant!(user.id, fn ->
      sums = if opts[:text], do: put_chunk_text!(user, pairs, pos, opts), else: %{}

      points =
        for {note_id, point_id} <- pairs do
          %{
            point_id: point_id,
            note_id: note_id,
            user_id: user.id,
            position: pos,
            char_start: 0,
            char_end: 1,
            slice_sum: Map.get(sums, note_id)
          }
        end

      for batch <- Enum.chunk_every(points, 1000),
          do: Repo.insert_all(Engram.Notes.ChunkPoint, batch)

      pairs |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Engram.Indexing.ChunkRows.recount!()
    end)

    :ok
  end

  # `insert_chunks!/4` with `:text`: every note's content becomes the text
  # (`write_note_body!/2`, under the row's AAD rule `Crypto.row_aad/3`), and
  # each note's row checksum is that of the chunk at `pos` search will
  # derive from it, for the row count the note will hold.
  # No chunk there: the checksum of the text itself, which search finds no
  # position for (it shows the payload, as for a note edited since).
  defp put_chunk_text!(user, pairs, pos, opts) do
    text = opts[:text]
    path = opts[:path] || "note.md"
    {:ok, dek} = Engram.Crypto.get_dek(user)
    ck = Engram.Crypto.dek_content_hash_key_from_bytes(dek)
    adds = pairs |> Enum.map(&elem(&1, 0)) |> Enum.frequencies()
    ids = Map.keys(adds)

    rows =
      Repo.all(
        from(n in Note,
          left_join: c in Engram.Notes.ChunkPoint,
          on: c.note_id == n.id,
          where: n.id in ^ids,
          group_by: n.id,
          select: {n.id, n.dek_version, count(c.point_id)}
        )
      )

    Map.new(rows, fn {id, dek_version, held} ->
      aad = Engram.Crypto.row_aad(%Note{id: id, dek_version: dek_version}, :notes, :content)
      {ct, nonce} = Envelope.encrypt(text, dek, aad)
      :ok = write_note_body!(id, content_ciphertext: ct, content_nonce: nonce)

      chunks = Engram.Indexing.display_chunks(text, path, held + adds[id], nil)
      shown = get_in(chunks, [pos, :text]) || text
      {id, Engram.Indexing.text_sum(ck, shown)}
    end)
  end

  @doc """
  Inserts a Vault row directly with valid phase-B ciphertext, bypassing
  billing checks and Oban side effects. The name is encrypted with empty
  AAD (legacy dek_version: 1) so rotation tests start with a row that
  actually needs to be re-encrypted.
  """
  def insert_vault!(user, name) do
    user =
      case user.encrypted_dek do
        nil ->
          {:ok, u} = Engram.Crypto.ensure_user_dek(user)
          u

        _ ->
          user
      end

    {:ok, dek} = Engram.Crypto.get_dek(user)
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
    vault_id = Ecto.UUID.generate()

    # Legacy encrypt: empty AAD (dek_version 1 — pre-AAD-bind)
    {ct, nonce} = Envelope.encrypt(name, dek, <<>>)

    seq = System.unique_integer([:positive, :monotonic])

    attrs = %{
      id: vault_id,
      user_id: user.id,
      slug: "vault-fixture-#{seq}",
      is_default: false,
      name_ciphertext: ct,
      name_nonce: nonce,
      name_hmac: Engram.Crypto.hmac_field(filter_key, name),
      dek_version: 1
    }

    Repo.insert!(
      struct(Vault, attrs),
      skip_tenant_check: true
    )
  end

  @doc """
  Inserts a `crdt_update_log` (tail) row with opaque placeholder bytes, for
  tests that only need a tail row to exist (or need one that never decrypts).
  `vault_id` is free: a foreign one is the #1318 corruption shape.
  """
  def opaque_tail_row!(user_id, vault_id, note_id) do
    Repo.insert!(
      %Engram.Notes.CrdtUpdateLog{
        note_id: note_id,
        user_id: user_id,
        vault_id: vault_id,
        update_ciphertext: <<1, 2, 3>>,
        update_nonce: <<0::96>>,
        inserted_at: DateTime.utc_now()
      },
      skip_tenant_check: true
    )
  end

  @doc """
  Trashes live notes as a delete leaves them: `deleted_at` plus the path
  columns a tombstone must hold (`notes_kind_shape`), which a live row on
  prod's shape does not have. For a test that needs only the row state, not
  the delete's side effects. `ids` are note ids of any tenant.
  """
  def trash_notes!(ids, at \\ DateTime.utc_now()) do
    for id <- List.wrap(ids) do
      %{user_id: user_id, vault_id: vault_id, dek_version: dek_version} =
        Repo.get!(Note, id, skip_tenant_check: true)

      user = Repo.get!(User, user_id, skip_tenant_check: true)
      vault = Repo.get!(Vault, vault_id, skip_tenant_check: true)
      {:ok, %{path: path}} = Engram.Notes.get_note_by_id(user, vault, id)
      {:ok, dek} = Engram.Crypto.get_dek(user)
      {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
      # The path's envelope in the row's own format, as the delete writes it.
      aad = Engram.Crypto.row_aad(:notes, :path, id, dek_version)
      set = [deleted_at: at] ++ Engram.Notes.path_kw(dek, filter_key, id, path, :keyed, aad)

      {:ok, {1, _}} =
        Repo.with_tenant(user_id, fn ->
          Repo.update_all(from(n in Note, where: n.id == ^id), set: set)
        end)
    end

    :ok
  end

  @doc """
  Phase B.3 helper — fetches the raw (un-decrypted) Note row by plaintext
  path. Tests that previously called `Repo.get_by!(Note, path: ..., user_id:
  ...)` no longer work because `path` is virtual. This translates the
  plaintext path into a `path_hmac` lookup using the user's filter key.
  """
  def raw_note_by_path!(user, path) do
    user = Engram.Repo.get!(User, user.id)
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
    hmac = Engram.Crypto.hmac_field(filter_key, path)

    {:ok, note} =
      Repo.with_tenant(user.id, fn ->
        # A tombstone or a mid-upgrade row holds its path; a live row on prod's
        # shape holds none, and only the product's own lookup finds it.
        where =
          case live_id_by_path(user, path) do
            nil -> dynamic([n], n.path_hmac == ^hmac)
            id -> dynamic([n], n.id == ^id)
          end

        from(n in Note, where: n.user_id == ^user.id, where: ^where)
        |> NoteBody.select_note()
        |> Repo.one!()
      end)

    note
  end

  @doc """
  Asserts that the live row `row` (`raw_note!/1`, or a writer's return) is
  stored at `path` as prod stores it: the name's hash and stamp, the path's
  folder row, and no path column.
  """
  def assert_stored_at!(user, row, path) do
    import ExUnit.Assertions

    alias Engram.Notes.Name

    {:ok, dek} = Engram.Crypto.get_dek(user)
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
    name = path |> String.split("/") |> List.last()

    assert {row.path_hmac, row.path_ciphertext, row.path_nonce} == {nil, nil, nil}
    assert row.name_hmac == Name.hmac(filter_key, name)
    assert {:ok, ^name} = Name.decrypt(:notes, dek, row.id, row.name_ciphertext, row.name_nonce)
    assert row.name_stamp == Name.stamp(row.name_nonce)

    folder = Rows.parent_path(path)

    %{^folder => folder_id} =
      Repo.with_tenant!(user.id, fn -> Rows.ids_by_path(user, row.vault_id, [folder]) end)

    assert row.folder_ref_id == folder_id
    :ok
  end

  defp live_id_by_path(user, path) do
    from(v in Engram.Vaults.Vault, where: v.user_id == ^user.id)
    |> Repo.all()
    |> Enum.find_value(fn vault ->
      case Engram.Notes.get_note(user, vault, path) do
        {:ok, note} -> note.id
        _ -> nil
      end
    end)
  end

  @doc """
  Phase B.3 helper — fetches the raw Attachment row by plaintext path.
  Mirror of `raw_note_by_path!/2` for attachments.
  """
  def raw_attachment_by_path!(user, path) do
    user = Engram.Repo.get!(User, user.id)
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
    hmac = Engram.Crypto.hmac_field(filter_key, path)

    {:ok, att} =
      Repo.with_tenant(user.id, fn ->
        Repo.one!(
          from(a in Attachment,
            where: a.user_id == ^user.id and a.path_hmac == ^hmac
          )
        )
      end)

    att
  end

  @doc """
  Inserts an Attachment row with legacy v1 encryption (empty AAD), mirroring
  what `insert_note!/3` does for notes. Content is written to the S3 adapter
  so rotation tests can round-trip the blob.

  Accepts `path`, `content` (plaintext binary), `mime_type`, `mtime`.
  Returns the inserted struct with `dek_version: 1`.
  """
  def insert_attachment!(user, vault, attrs \\ %{}) do
    user = with_dek(user)
    {row, path} = attachment_row(user, vault, attrs)

    # DB-enforced NOT NULL on seq (NULL rows vanish from the sync feed).
    {:ok, seq} = Repo.with_tenant(user.id, fn -> Engram.Vaults.next_seq!(vault.id) end)

    inserted =
      Repo.insert!(
        struct(Attachment, Map.put(row, :seq, seq)),
        skip_tenant_check: true
      )

    # Splice virtual path so callers can read att.path
    %{inserted | path: path}
  end

  @doc """
  An attachment as the server route wrote it before #2896: format v1 (the
  whole object under the DEK, content AAD bound to the row id) with a v1
  `content_hash` (HMAC over the plaintext). Writes the row through
  `Engram.Attachments.upsert_attachment/3`, then rewrites its blob and
  content columns in place, so every other column (path keys, folder ref,
  seq) is what the live write path produces. Returns the reloaded row with
  `path` set.
  """
  def v1_attachment!(user, vault, path, bytes) do
    import Ecto.Query, only: [from: 2]

    user = with_dek(user)
    {:ok, att} = Engram.Attachments.upsert_attachment(user, vault, %{path: path, content: bytes})
    row = Repo.get!(Attachment, att.id, skip_tenant_check: true)

    {:ok, dek} = Engram.Crypto.get_dek(user)
    {:ok, content_key} = Engram.Crypto.dek_content_hash_key(user)
    # The reader's rule: content AAD from DEK version 2 on, empty before.
    aad =
      if is_integer(row.dek_version) and row.dek_version >= 2,
        do: Engram.Crypto.aad_for_row(:attachments, :content, row.id),
        else: <<>>

    {ct, nonce} = Envelope.encrypt(bytes, dek, aad)

    {:ok, version} =
      Engram.Storage.written_version(Engram.Storage.adapter().put(row.storage_key, ct, []))

    {1, _} =
      Repo.update_all(
        from(a in Attachment, where: a.id == ^row.id),
        [
          set: [
            encryption_version: 1,
            content_nonce: nonce,
            wrapped_file_key: nil,
            file_key_nonce: nil,
            upload_id: nil,
            segment_size: nil,
            segment_count: nil,
            content_hash: Engram.Crypto.hmac_content_hash(content_key, bytes),
            content_hash_version: 1,
            content_hash_key_version: nil,
            storage_version_id: version
          ]
        ],
        skip_tenant_check: true
      )

    %{Repo.get!(Attachment, row.id, skip_tenant_check: true) | path: path}
  end

  @doc """
  An attachment at a note's path, as rows stored before
  `Engram.Attachments.note_path_gate/1` are: written through
  `upsert_attachment/3` at a sibling `.txt` path, then its path columns
  rewritten the way a move writes them. Returns the row with `path` set.
  """
  def note_path_attachment!(user, vault, path, content \\ "old") do
    import Ecto.Query, only: [from: 2]
    alias Engram.Attachments
    user = with_dek(user)

    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{path: path <> ".txt", content: content})

    {:ok, dek} = Engram.Crypto.get_dek(user)
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)

    hmacs =
      {Engram.Crypto.hmac_field(filter_key, path),
       Engram.Crypto.hmac_field(filter_key, Engram.Links.basename_key(path))}

    format = Engram.Crypto.RowFormat.fresh(att.id)
    cols = Attachments.path_attrs(dek, format, path, hmacs)

    Repo.with_tenant!(user.id, fn ->
      _ = Engram.Vaults.lock_seq!(vault.id)
      {:ok, ref} = Rows.ensure(user, vault.id, Engram.Notes.Helpers.extract_folder(path))
      set = Map.to_list(cols) ++ Rows.attachment_ref(ref, cols.path_nonce)

      {1, _} =
        Repo.update_all(from(a in Attachments.Attachment, where: a.id == ^att.id), set: set)
    end)

    %{Repo.get!(Attachments.Attachment, att.id, skip_tenant_check: true) | path: path}
  end

  @doc """
  Writes the open upload session `id` to `path`. Every start refuses a
  note's path, so this is a session opened there before that rule.
  """
  def repoint_upload!(user, id, path) do
    import Ecto.Query, only: [from: 2]

    user = with_dek(user)
    {:ok, dek} = Engram.Crypto.get_dek(user)
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
    {ct, nonce} = Envelope.encrypt(path, dek, Engram.Attachments.Uploads.path_aad(id))
    hmac = Engram.Crypto.hmac_field(filter_key, path)

    {1, _} =
      Repo.update_all(
        from(u in Engram.Attachments.Upload, where: u.id == ^id),
        [set: [path_ciphertext: ct, path_nonce: nonce, path_hmac: hmac]],
        skip_tenant_check: true
      )

    :ok
  end

  @doc """
  `Engram.Attachments.get_attachment/3` with a format-v2 row's content read
  into a binary, as format v1 returns it. Every server-route write is v2
  since #2896, so a test that compares bytes reads them through here. The
  first segment error comes back as the call's own `{:error, reason}`.
  """
  def get_attachment(user, vault, path) do
    case Engram.Attachments.get_attachment(user, vault, path) do
      {:ok, %{content: {:segments, stream}} = att} ->
        stream
        |> Enum.reduce_while({:ok, []}, fn
          {:ok, bytes}, {:ok, acc} -> {:cont, {:ok, [acc | bytes]}}
          {:error, _} = err, _acc -> {:halt, err}
        end)
        |> case do
          {:ok, iodata} -> {:ok, %{att | content: IO.iodata_to_binary(iodata)}}
          err -> err
        end

      other ->
        other
    end
  end

  @doc """
  `insert_attachment!/3` for many attachments of one vault in two
  statements (one seq block, one INSERT) instead of two per attachment.
  Each entry is the attrs `insert_attachment!/3` takes; the rows and blobs
  are the ones it writes. Returns the ids, in order.

  `placed: true` points each at its folder's row (made here if missing), as
  every app writer does (`Rows.attachment_ref/2`), for a test of a folder
  that holds many.
  """
  def insert_attachments!(user, vault, entries, opts \\ [])
  def insert_attachments!(_user, _vault, [], _opts), do: []

  def insert_attachments!(user, vault, entries, opts) do
    user = with_dek(user)
    now = DateTime.utc_now(:second)
    fields = Attachment.__schema__(:fields)

    rows =
      for entry <- entries do
        {row, path} = attachment_row(user, vault, entry)

        # The struct's defaults, as `Repo.insert!/2` writes them; nil
        # columns left to their column default, as it leaves them.
        Attachment
        |> struct(row)
        |> Map.take(fields)
        |> Map.merge(%{created_at: now, updated_at: now})
        |> Map.reject(fn {_, v} -> is_nil(v) end)
        |> then(&{&1, Path.dirname(path)})
      end

    Repo.with_tenant!(user.id, fn ->
      last = Engram.Vaults.next_seq_block!(vault.id, length(rows))

      rows =
        if opts[:placed], do: placed_rows(user, vault, rows), else: Enum.map(rows, &elem(&1, 0))

      rows = Enum.with_index(rows, last - length(rows) + 1)

      Repo.insert_all(
        Attachment,
        Enum.map(rows, &Map.put(elem(&1, 0), :seq, elem(&1, 1)))
      )

      Enum.map(rows, &elem(&1, 0).id)
    end)
  end

  defp placed_rows(user, vault, rows) do
    folders = for {_, folder} <- rows, folder != ".", uniq: true, do: folder
    {:ok, refs} = Rows.ensure_all(user, vault.id, folders)

    for {row, folder} <- rows,
        do: Map.merge(row, Map.new(Rows.attachment_ref(refs[folder], row.path_nonce)))
  end

  # The `attachments` row `insert_attachment!/3` writes, all but `seq`, and
  # its path (virtual on the schema). Writes the blob to storage. `user`
  # already holds its DEK (`with_dek/1`, once per call, not per row).
  defp attachment_row(user, vault, attrs) do
    attrs = Enum.into(attrs, %{}, fn {k, v} -> {to_string(k), v} end)

    path =
      Map.get(attrs, "path", "test/att-#{System.unique_integer([:positive, :monotonic])}.bin")

    content = Map.get(attrs, "content", <<0, 1, 2, 3>>)
    mime_type = Map.get(attrs, "mime_type", "application/octet-stream")
    mtime = Map.get(attrs, "mtime", 0.0)

    {:ok, dek} = Engram.Crypto.get_dek(user)
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
    {:ok, content_key} = Engram.Crypto.dek_content_hash_key(user)

    att_id = Ecto.UUID.generate()
    storage_key = Engram.Storage.object_key(user.id, vault.id, att_id)

    # Legacy v1 encrypt: empty AAD
    {content_ct, content_nonce} = Envelope.encrypt(content, dek, <<>>)
    {path_ct, path_nonce} = Envelope.encrypt(path, dek, <<>>)

    # Write ciphertext blob to storage
    {:ok, _} =
      Engram.Storage.written_version(
        Engram.Storage.adapter().put(storage_key, content_ct, content_type: mime_type)
      )

    row = %{
      id: att_id,
      user_id: user.id,
      vault_id: vault.id,
      path_ciphertext: path_ct,
      path_nonce: path_nonce,
      path_hmac: Engram.Crypto.hmac_field(filter_key, path),
      basename_hmac: Engram.Crypto.hmac_field(filter_key, Engram.Links.basename_key(path)),
      content_hash: Engram.Crypto.hmac_content_hash(content_key, content),
      content_nonce: content_nonce,
      storage_key: storage_key,
      mime_type: mime_type,
      size_bytes: byte_size(content),
      mtime: mtime,
      encryption_version: 1,
      dek_version: 1
    }

    {Map.merge(row, Map.new(Engram.Links.path_keys(filter_key, path, path_nonce))), path}
  end

  @doc """
  Raw (encrypted, un-decrypted) note row straight from the DB — for tests
  asserting persisted column state (seq, ciphertext bytes, deleted_at).
  """
  def raw_note_row!(user, id) do
    {:ok, row} =
      Engram.Repo.with_tenant(user.id, fn ->
        Note |> where([n], n.id == ^id) |> NoteBody.select_note() |> Repo.one()
      end)

    row
  end

  @doc """
  Every `kind = 'note'` row of `user_id` whose `note_bodies` row is missing
  or disagrees with its `notes` row, as `{id, [column]}`: owner, key
  version, head, and for each body pair an envelope under the `notes` nonce
  (nothing when the nonce is NULL). Restated here independently of
  `Engram.Notes.NoteBody`. Ids and column names only, never content. `[]`
  means in step.
  """
  def note_body_divergence(user_id) do
    differs = fn body, nonce ->
      prefix =
        "CASE WHEN length(n.#{nonce}) = 13 THEN n.#{nonce} ELSE '\\x00'::bytea || n.#{nonce} END"

      """
      CASE WHEN n.#{nonce} IS NULL THEN b.#{body} IS NOT NULL
        ELSE b.#{body} IS NULL OR substring(b.#{body} FROM 1 FOR 13) <> substring((#{prefix}) FROM 1 FOR 13) END
      """
    end

    %{rows: rows} =
      Engram.Repo.query!(
        """
        SELECT n.id::text,
          b.note_id IS NULL,
          b.user_id IS DISTINCT FROM n.user_id,
          b.key_version IS DISTINCT FROM
            (CASE WHEN n.dek_version BETWEEN 0 AND 32767 THEN n.dek_version ELSE 0 END),
          #{differs.("content_ct", "content_nonce")},
          #{differs.("crdt_ct", "crdt_state_nonce")},
          b.crdt_head IS DISTINCT FROM (CASE WHEN n.crdt_head ~ '^[A-Za-z0-9_-]{43}$'
            THEN decode(translate(n.crdt_head, '-_', '+/') || '=', 'base64') END)
        FROM notes n LEFT JOIN note_bodies b ON b.note_id = n.id
        WHERE n.user_id = $1 AND n.kind = 'note'
        """,
        [Ecto.UUID.dump!(user_id)]
      )

    names = [:missing, :user_id, :key_version, :content, :crdt, :head]

    for [id | flags] <- rows, Enum.any?(flags) do
      {id, for({name, true} <- Enum.zip(names, flags), do: name)}
    end
  end

  @doc """
  The stored note row `id` as every read loads it: the `notes` columns plus
  the body ciphertexts from `note_bodies` (`NoteBody.select_note/2`; the
  two ciphertexts are virtual on `Note` since R8(b2), so `Repo.get!/3` or
  `Repo.reload!/2` leaves them nil). No tenant scope.
  """
  def raw_note!(%{id: id}), do: raw_note!(id)
  def raw_note!(id), do: raw_note(id) || raise(Ecto.NoResultsError, queryable: Note)

  @doc "As `raw_note!/1`, nil when there is no such row."
  def raw_note(id) do
    Note
    |> where([n], n.id == ^id)
    |> NoteBody.select_note()
    |> Repo.one(skip_tenant_check: true)
  end

  @doc """
  Bloats `note`'s stored Yjs state, text unchanged, so
  `Engram.Notes.CrdtCompaction` has something to rebuild: `rounds` writes,
  each under a fresh client id, adding and removing one character. Returns
  the bloated state.
  """
  def bloat_crdt_state!(user, note, rounds \\ 300) do
    {:ok, state} = Crypto.decrypt_crdt_state(raw_note!(note.id), user)

    bloated =
      Enum.reduce(1..rounds, state, fn _, acc ->
        {:ok, doc} = CrdtBridge.doc_from_state(acc)
        body = Yex.Doc.get_text(doc, "content")
        :ok = Yex.Text.insert(body, 0, "x")
        :ok = Yex.Text.delete(body, 0, 1)
        {:ok, next} = Yex.encode_state_as_update(doc)
        next
      end)

    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(bloated, user, note.id)
    write_note_body!(note.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
    bloated
  end

  @doc """
  Writes `values` (a keyword list of `Note` fields, e.g. a tampered or
  legacy ciphertext) onto note `id` behind the writers' back: the `notes`
  columns with a raw `update_all`, the body ciphertexts into `note_bodies`
  (where every read takes them; virtual on `Note` since R8(b2)). A body
  pair given half (only the ciphertext, or only the nonce) keeps the other
  half the note holds, so the stored envelope is exactly what the test set.
  """
  def write_note_body!(id, values) do
    values = Map.new(values)
    notes = values |> NoteBody.notes_row() |> Map.to_list()

    if notes != [],
      do:
        Repo.update_all(from(n in Note, where: n.id == ^id), [set: notes],
          skip_tenant_check: true
        )

    current = raw_note!(id)

    pairs =
      for pair <- [
            [:content_ciphertext, :content_nonce],
            [:crdt_state_ciphertext, :crdt_state_nonce]
          ],
          Enum.any?(pair, &Map.has_key?(values, &1)),
          f <- pair,
          into: %{},
          do: {f, Map.get(values, f, Map.get(current, f))}

    # Raw, not `put!/2`: `put!/2` skips a rewrite under an unchanged nonce
    # (the accepted nonce-only check), and a tampered envelope keeps it.
    merged = fn ct, nonce -> if ct, do: if(nonce, do: Envelope.merge(nonce, ct), else: ct) end
    sets = []

    sets =
      if Map.has_key?(pairs, :content_ciphertext),
        do: [{"content_ct", merged.(pairs.content_ciphertext, pairs.content_nonce)} | sets],
        else: sets

    sets =
      if Map.has_key?(pairs, :crdt_state_ciphertext),
        do: [
          {"crdt_ct", merged.(pairs.crdt_state_ciphertext, pairs.crdt_state_nonce)},
          {"crdt_head", nil} | sets
        ],
        else: sets

    if sets != [] do
      assigns =
        sets |> Enum.with_index(2) |> Enum.map_join(", ", fn {{c, _}, i} -> "#{c} = $#{i}" end)

      %{num_rows: n} =
        Repo.query!(
          "UPDATE note_bodies SET #{assigns} WHERE note_id = $1",
          [Ecto.UUID.dump!(id) | Enum.map(sets, &elem(&1, 1))]
        )

      if n == 0, do: NoteBody.put!({id, pairs})
    end

    :ok
  end

  @doc """
  Inserts a hand-built note row (a `%Note{}` or changeset, e.g. a legacy
  envelope a test builds) and its body row, as an app writer does: the
  body ciphertexts are virtual on `Note` (R8(b2)), so `Repo.insert!/2`
  alone would drop them. Returns the note with them set.

  A note row with no `folder_ref_id` is placed at `folder:` (the folder
  of its path, default the root), as every writer places it
  (`notes_live_folder_ref_check`).
  """
  def insert_note_row!(note_or_changeset, opts \\ []) do
    {folder, opts} = Keyword.pop(opts, :folder, "")
    cs = placed(Ecto.Changeset.change(note_or_changeset), folder)
    note = Repo.insert!(cs, Keyword.put_new(opts, :skip_tenant_check, true))

    values = cs |> Ecto.Changeset.apply_changes() |> Map.take(NoteBody.body_fields())

    _ = NoteBody.put!({note.id, values})
    struct(note, values)
  end

  @doc """
  Fills `folder` with exactly `n` direct children, for large-folder rename
  and move tests: 5 empty subfolder rows, `atts` attachments (the
  caller stubs storage), the rest notes in one bulk insert. The folder rows
  exist first, so `notes_set_folder_ref` gives every note its reference.
  """
  def fill_folder!(user, vault, folder, n, atts \\ 2) when n >= 5 + atts do
    # One key for the rows and the notes: a user without a DEK would get one
    # minted by each writer below.
    user = with_dek(user)
    subfolders = for i <- 1..5, do: "#{folder}/s#{i}"

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Rows.ensure_all(user, vault.id, [folder | subfolders])
      end)

    for i <- 1..atts//1 do
      {:ok, _} =
        Engram.Attachments.upsert_attachment(user, vault, %{
          "path" => "#{folder}/a#{i}.png",
          "content_base64" => Base.encode64("x")
        })
    end

    insert_notes!(user, vault, for(i <- 1..(n - 5 - atts), do: %{"path" => "#{folder}/n#{i}.md"}))
    :ok
  end

  @doc """
  Gives every unkeyed live note of `vault` a random `name_key`, which no probe
  can match. In prod every live note is keyed; with a few of a thousand keyed,
  `name_key` looks no more selective than the tenant columns and a plan test
  of a name-key probe turns on cost ties. ANALYZE after it.
  """
  def key_notes!(vault) do
    Repo.query!(
      "UPDATE notes SET name_key = sha512(id::text::bytea) " <>
        "WHERE vault_id = $1 AND name_key IS NULL AND kind = 'note' AND deleted_at IS NULL",
      [Ecto.UUID.dump!(vault.id)]
    )

    :ok
  end

  @doc """
  Names every live note of `vault` that a fixture wrote without one, as the
  `note_name` backfill does (`Engram.Workers.BackfillNoteNames`): prod's
  shape, so a folder move takes the write stop instead of refusing
  `not_derivable`. Returns `:ok`.
  """
  def name_notes!(user, vault) do
    ids =
      Repo.with_tenant!(user.id, fn ->
        Repo.all(
          from(n in Note,
            where: n.vault_id == ^vault.id and n.kind == "note" and is_nil(n.deleted_at),
            select: n.id
          )
        )
      end)

    for chunk <- Enum.chunk_every(ids, 200) do
      Engram.Workers.BackfillNoteNames.heal_window(:notes, chunk, %{repo: Repo, user_id: user.id})
    end

    :ok
  end

  @doc """
  The mid-upgrade shape, for a suite about stored paths (a self-host before
  release P's drop): the live-path indexes and link-key columns are there,
  live writes keep the path and `notes_name_live` is not built, for this
  test only. Call it in `setup`, before the rows are written. The indexes
  are not only for plans: with `notes_path_live` gone every vault reads as
  holding a note found only by name (`Engram.Folders.WalkSql.keyless/0`).
  Sync suites only: the drop locks `notes` until the sandbox rolls back.
  """
  def keyed_paths! do
    Repo.query!("DROP INDEX IF EXISTS #{NotesPathExpand.unique_index()}")

    # The drops migration's own `down`, as NotesPathContractTest restores it.
    migration = Engram.MigrationFile.load!("20261129100000_drop_notes_path_keys_drops.exs")

    for sql <- migration.restore_statements(),
        do: Repo.query!(String.replace(sql, " CONCURRENTLY", ""))

    usable_now!()
    keyed_writes!()
  end

  # A plain CREATE INDEX over a broken HOT chain (rows an earlier suite
  # committed and updated, not yet pruned) sets `indcheckxmin`: the planner
  # skips the index until this transaction is over, and `QueryPlan.fresh!/1`
  # clears it on the non-unique ones only (CLUSTER rebuilds a unique index
  # without its check, and then leaves the flag). It protects snapshots older
  # than the index. There are none: this transaction holds the table locked
  # and is READ COMMITTED, so each later statement takes a new snapshot.
  defp usable_now! do
    Repo.query!(
      "UPDATE pg_index SET indcheckxmin = false " <>
        "WHERE indrelid = 'notes'::regclass AND indcheckxmin"
    )
  end

  @doc """
  `keyed_paths!/0` without the DDL, for a suite that commits its rows (a
  `notes` lock held by the sandbox would block them) or an async one.
  """
  def keyed_writes! do
    :ok = Engram.ServiceConfig.put_override(:path_contracted, false)
    :ok = Engram.ServiceConfig.put_override(:path_write_gate, false)
    false = PathWrites.stop?()
    :ok
  end

  @doc """
  `setup {Engram.Fixtures, :mid_upgrade_shape}` for a suite about the shape a
  self-host is on before release P: stored paths (`keyed_paths!/0`). Its folder
  marker rows come from `insert_marker!/4`. For a suite wholly about that shape. One that has tests prod's
  shape can run too takes `shape_by_tag/1`, so those run as prod does.
  """
  def mid_upgrade_shape(_context), do: keyed_paths!()

  @doc """
  `setup {Engram.Fixtures, :shape_by_tag}`: `mid_upgrade_shape/1` for the
  tests tagged `:mid_upgrade_shape`, prod's shape for the rest of the suite.
  Put it before any setup that writes rows. Sync suites only.
  """
  def shape_by_tag(%{mid_upgrade_shape: true} = context), do: mid_upgrade_shape(context)
  def shape_by_tag(_context), do: :ok

  @doc """
  A live folder marker (`kind = 'folder'`) as an older release wrote it: the
  note row, and its explicit folder row, which keeps the marker's id.
  `flagged: false` leaves the folder row out: a marker the `folder_table`
  ledger has not reached. No code writes one now; a self-host still holds them.
  """
  def insert_marker!(user, vault, folder, opts \\ []) do
    user = with_dek(user)
    {:ok, dek} = Crypto.get_dek(user)
    {:ok, filter_key} = Crypto.dek_filter_key(user)
    id = Engram.Notes.mint_id()
    {ct, nonce} = Envelope.encrypt(folder, dek, Crypto.aad_for_row(:notes, :folder, id))

    {:ok, marker} =
      Repo.with_tenant(user.id, fn ->
        marker =
          %Note{id: id}
          |> Note.changeset(%{
            kind: "folder",
            user_id: user.id,
            vault_id: vault.id,
            version: 1,
            dek_version: Crypto.row_version_aad_bound(),
            mtime: System.os_time(:second) + 0.0,
            folder_ciphertext: ct,
            folder_nonce: nonce,
            folder_hmac: Crypto.hmac_field(filter_key, folder)
          })
          |> Ecto.Changeset.put_change(:seq, Engram.Vaults.next_seq!(vault.id))
          |> Repo.insert!()

        if Keyword.get(opts, :flagged, true),
          do: Engram.Folders.Rows.ensure!(user, vault.id, folder, explicit: id)

        marker
      end)

    %{marker | folder: folder}
  end

  @doc "`insert_marker!/3` for each of `folders`, in order."
  def insert_markers!(user, vault, folders),
    do: Enum.map(folders, &insert_marker!(user, vault, &1))

  @doc "The paths of the vault's live folder markers, sorted."
  def live_markers(user, vault) do
    {:ok, dek} = Crypto.get_dek(user)

    from(n in Note,
      where: n.vault_id == ^vault.id and n.kind == "folder" and is_nil(n.deleted_at)
    )
    |> Repo.all(skip_tenant_check: true)
    |> Enum.map(fn m ->
      aad = Crypto.row_aad(:notes, :folder, m.id, m.dek_version)
      {:ok, folder} = Envelope.decrypt(m.folder_ciphertext, m.folder_nonce, dek, aad)
      folder
    end)
    |> Enum.sort()
  end

  @doc """
  `setup {Engram.Fixtures, :cached_write_gates}` for a suite that counts
  statements: the write gates (`Engram.Notes.PathWrites`) read the catalog and
  keep the answer a minute, as in prod, where config/test.exs has the name
  guard read it on every call. App env, not a process override, so a channel
  or a job sees it too: sync suites only.
  """
  def cached_write_gates(_context), do: write_gates_env!(:read)

  @doc """
  `setup {Engram.Fixtures, :keyed_paths_everywhere}`: `keyed_paths!/0` for a
  suite whose writes run in a channel process, which sees no process
  override. App env: sync suites only.
  """
  def keyed_paths_everywhere(_context) do
    :ok = keyed_paths!()
    write_gates_env!(false)
  end

  defp write_gates_env!(value) do
    keys = [:path_write_gate, :path_contracted]
    prior = Map.new(keys, &{&1, Application.fetch_env!(:engram, &1)})
    for key <- keys, do: Application.put_env(:engram, key, value)
    Engram.Cache.clear_local(:path_write_gate)

    # Filled here, so no counted call pays the catalog reads by accident.
    _ = PathWrites.stop?()
    _ = Location.names_only?()
    _ = PathWrites.name_guard_valid?()

    ExUnit.Callbacks.on_exit(fn ->
      for {key, value} <- prior, do: Application.put_env(:engram, key, value)
      Engram.Cache.clear_local(:path_write_gate)
    end)

    :ok
  end

  @doc "The folders a user made (`Notes.list_explicit_folders/2`), sorted."
  def explicit_folders(user, vault) do
    {:ok, folders} = Engram.Notes.list_explicit_folders(user, vault)
    Enum.sort(folders)
  end

  @doc "Every live note's path as a reader is shown it, sorted."
  def live_paths(user, vault) do
    ids =
      Repo.all(
        from(n in Note,
          where: n.vault_id == ^vault.id and n.kind == "note" and is_nil(n.deleted_at),
          select: n.id
        ),
        skip_tenant_check: true
      )

    {:ok, found} = Engram.Notes.get_note_meta_by_ids(user, vault, ids)
    found |> Map.values() |> Enum.map(& &1.path) |> Enum.sort()
  end

  @doc """
  Names off (`Engram.Notes.Location.on?/0`): the `note_name` ledger as the
  test DB holds it, not done. The only way off since release P retired the
  `name_reads` kill switch, and only before its drop: after it names are
  always on, so this turns `path_contracted` off too.
  """
  def names_off! do
    :ok = Engram.ServiceConfig.put_override(:path_contracted, false)
    :ok = Engram.ServiceConfig.put_override(:name_reads_ledger, :read)
    Engram.Cache.clear_local(:note_name)
    false = Location.on?()
    :ok
  end

  @doc """
  Runs release P's drop (`Engram.Release.NotesPathContract.statements/0`)
  inside the test's sandbox transaction, rolled back with it (without
  CONCURRENTLY, which a transaction refuses), and points
  `Engram.Notes.PathWrites.contracted?/0` at the catalog. `:indexes`
  stops before the column ALTER (a drop whose ALTER deferred).
  """
  def path_contract!(upto \\ :all) do
    sqls = Engram.Release.NotesPathContract.statements()
    sqls = if upto == :indexes, do: Enum.drop(sqls, -1), else: sqls
    for sql <- sqls, do: Repo.query!(String.replace(sql, " CONCURRENTLY", ""))

    :ok = Engram.ServiceConfig.put_override(:path_contracted, :db)
    true = PathWrites.contracted?()
    :ok
  end

  @doc """
  Builds release L's `notes_name_live` inside the test's sandbox transaction
  (a test on an older shape has dropped it), so the rollback undoes it.
  """
  def name_live_index! do
    Engram.ProdShape.recontract!(Repo, NotesPathExpand)
  end

  @doc """
  Gives the live note `holder` the name of `path` (a note in the same folder)
  while it keeps its own path: a stale name key. Every path lookup finds
  `path` free, but `notes_name_live` (release L) holds the slot. Returns
  `holder`.
  """
  def stale_name_holder!(user, vault, holder, path) do
    name_live_index!()

    {:ok, other} =
      Engram.Notes.upsert_note(user, vault, %{"path" => path, "content" => "x"}, actor: "api")

    id = &Ecto.UUID.dump!/1

    %{rows: [[name]]} =
      Engram.Repo.query!("SELECT name_hmac FROM notes WHERE id = $1", [id.(other.id)])

    Engram.Repo.query!("DELETE FROM notes WHERE id = $1", [id.(other.id)])
    Engram.Repo.query!("UPDATE notes SET name_hmac = $2 WHERE id = $1", [id.(holder.id), name])
    holder
  end

  @doc """
  Puts `notes.content_ciphertext` and `notes.crdt_state_ciphertext` back,
  empty, inside the test's sandbox transaction (the R8(e) drop's `down`),
  for tests of the migrations a self-hoster who skips releases still runs
  before that drop (20261107120000, 20261110130000, 20261111000100) and of
  the legacy rows they read. Rolled back with the test. Call it before
  inserting rows.
  """
  def legacy_body_columns! do
    Engram.MigrationFile.load!("20261118100000_drop_notes_body_ciphertext_columns_drops.exs").run_down(
      Engram.Repo
    )

    :ok
  end

  @doc """
  Sets a note's `notes` content and CRDT state ciphertexts to the envelopes
  its body row holds: the row a release before R8(b2) (which still wrote
  those columns) leaves. For the pre-split copy (`NoteSplit`, migration
  20261107120000) and the readers that must ignore a dead copy. Needs
  `legacy_body_columns!/0` first (R8(e) dropped the columns).
  """
  def old_release_notes_copy!(note_id) do
    Engram.Repo.query!(
      """
      UPDATE notes AS n SET content_ciphertext = substring(b.content_ct FROM 14),
        crdt_state_ciphertext = substring(b.crdt_ct FROM 14)
      FROM note_bodies AS b WHERE b.note_id = n.id AND n.id = $1
      """,
      [Ecto.UUID.dump!(note_id)]
    )

    :ok
  end

  @doc """
  A pre-nonce note whose body column is NULL: the `notes` content nonce
  NULL and its ciphertext the whole envelope (the layout before nonces had
  their own column), and the body row's content NULL. The state the R8(c)
  owner repair once left behind (#2545 review MED-1).
  """
  def pre_nonce_null_body!(note_id) do
    id = Ecto.UUID.dump!(note_id)

    Engram.Repo.query!(
      """
      UPDATE notes AS n SET content_ciphertext = b.content_ct, content_nonce = NULL
      FROM note_bodies AS b WHERE b.note_id = n.id AND n.id = $1
      """,
      [id]
    )

    Engram.Repo.query!("UPDATE note_bodies SET content_ct = NULL WHERE note_id = $1", [id])
    :ok
  end

  @doc """
  Runs migration 20261107120000 (R8(c): every note gets its body row before
  boot) on the test's sandbox connection, as an upgrade runs it. `role:`
  runs it as that database role (`"engram_app"`: RLS enforced, no bypass).
  """
  def complete_split!(opts \\ []) do
    mod = Engram.MigrationFile.load!("20261107120000_note_bodies_complete_split_migrate.exs")
    repo = Keyword.get(opts, :repo, Engram.Repo)

    case {opts[:only_load], Keyword.fetch(opts, :role)} do
      {true, _} ->
        :ok

      {_, {:ok, role}} ->
        # SESSION AUTHORIZATION, not SET ROLE: a role reset lands back on
        # this role, not the suite's superuser (rls-enforcement-testing-traps
        # trap 6). In the sandbox transaction, so `LOCAL` lasts the run.
        Engram.Repo.query!("SET LOCAL SESSION AUTHORIZATION #{role}")

        try do
          mod.complete_split(repo)
        after
          Engram.Repo.query!("SET LOCAL SESSION AUTHORIZATION DEFAULT")
        end

      {_, :error} ->
        mod.complete_split(repo)
    end
  end

  @doc """
  Re-stamps a note's `note_bodies` row from its `notes` row (owner, key
  version, head, and each nonce in front of the body's own ciphertext), as
  the dropped `notes_sync_body` trigger did. A test that writes `notes`
  nonces or the head directly calls this to put them where they are read.
  The body ciphertexts themselves are written with `write_note_body!/2`.
  """
  def mirror_body!(note_id) do
    merged = fn nonce, body ->
      ct = "substring(b.#{body} FROM 14)"

      """
      CASE WHEN b.#{body} IS NULL THEN NULL
        WHEN n.#{nonce} IS NULL THEN b.#{body}
        WHEN length(n.#{nonce}) = 13 THEN n.#{nonce} || #{ct}
        ELSE '\\x00'::bytea || n.#{nonce} || #{ct} END
      """
    end

    %{num_rows: 1} =
      Engram.Repo.query!(
        """
        UPDATE note_bodies AS b SET
          user_id = n.user_id,
          key_version = CASE WHEN n.dek_version BETWEEN 0 AND 32767 THEN n.dek_version ELSE 0 END,
          content_ct = #{merged.("content_nonce", "content_ct")},
          crdt_ct = #{merged.("crdt_state_nonce", "crdt_ct")},
          crdt_head = CASE WHEN n.crdt_head ~ '^[A-Za-z0-9_-]{43}$'
            THEN decode(translate(n.crdt_head, '-_', '+/') || '=', 'base64') END
        FROM notes AS n WHERE n.id = b.note_id AND n.id = $1
        """,
        [Ecto.UUID.dump!(note_id)]
      )

    :ok
  end

  @doc """
  Inserts an active subscription for a user.

  Accepts optional attribute overrides (status, tier, etc.).
  """
  def subscription_fixture(user, attrs \\ %{}) do
    defaults = %{
      user_id: user.id,
      status: "active",
      tier: "starter",
      paddle_customer_id: "ctm_#{System.unique_integer([:positive])}",
      paddle_subscription_id: "sub_#{System.unique_integer([:positive])}"
    }

    Repo.insert!(
      struct(Engram.Billing.Subscription, Map.merge(defaults, attrs)),
      skip_tenant_check: true
    )
  end

  @doc """
  A Paddle transaction as `GET /transactions` returns it: completed and
  nonzero by default, so it has an invoice. Override `status` or
  `grand_total` for the invoice-less shapes ($0 trial start, draft, ...).
  """
  def paddle_transaction(id, attrs \\ %{}) do
    %{
      "id" => id,
      "status" => Map.get(attrs, :status, "completed"),
      "details" => %{
        "totals" => %{
          "grand_total" => Map.get(attrs, :grand_total, "2000"),
          "currency_code" => "USD"
        }
      },
      "payments" => []
    }
  end
end
