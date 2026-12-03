defmodule Engram.FolderRows do
  @moduledoc false
  # Raw superuser rows for the folders-table tests: seeding a folder without
  # the app's writer, and reading the table back (`tree/1`, `ref/2`, `row/1`).
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Repo

  @doc "Inserts one folder row; returns its id. Opts: `:parent`, `:deleted_at`."
  def insert!(user, vault, name_hmac, opts \\ []) do
    id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO folders (id, vault_id, user_id, parent_id, name_ciphertext, name_nonce,
                           name_hmac, dek_version, deleted_at)
      VALUES ($1, $2, $3, $4, '\\x00', '\\x00', $5, 2, $6)
      """,
      [
        Ecto.UUID.dump!(id),
        Ecto.UUID.dump!(vault.id),
        Ecto.UUID.dump!(user.id),
        opts[:parent] && Ecto.UUID.dump!(opts[:parent]),
        name_hmac,
        opts[:deleted_at]
      ]
    )

    id
  end

  @doc """
  The vault's root row (`Engram.Folders.Rows.root_id/1`) with placeholder
  name bytes, as `insert!/4` seeds rows: for a vault whose user has no DEK.
  Kept if one exists. Returns its id. `query` runs the statement (default
  `Repo.query!/2`; a test on its own connection passes its runner).
  """
  def insert_placeholder_root!(vault_id, query \\ &Repo.query!/2) do
    insert_placeholder_roots!([vault_id], query)
    vault_id
  end

  @doc "`insert_placeholder_root!/2` for many vaults, in one statement."
  def insert_placeholder_roots!(vault_ids, query \\ &Repo.query!/2) do
    query.(
      """
      INSERT INTO folders (id, vault_id, user_id, parent_id, name_ciphertext, name_nonce,
                           name_hmac, dek_version)
      SELECT v.id, v.id, v.user_id, NULL, '\\x00', '\\x00', '\\x00', 2 FROM vaults v
      WHERE v.id = ANY($1)
      ON CONFLICT DO NOTHING
      """,
      [Enum.map(vault_ids, &Ecto.UUID.dump!/1)]
    )

    :ok
  end

  @doc """
  The vault's root folder row as a step 1b writer leaves it
  (`Engram.Folders.Rows.root_id/1`: the vault's id, no parent, the empty
  name, encrypted and keyed like any row; kept if a writer made it), and
  `notes` (ids) pointed at it. Returns the root id.
  """
  def insert_root!(user, vault, note_ids \\ []) do
    alias Engram.Folders.{Folder, Rows}

    {:ok, dek} = Crypto.get_dek(user)
    {:ok, fk} = Crypto.dek_filter_key(user)
    id = Rows.root_id(vault.id)
    {ct, nonce} = Rows.encrypt_name(dek, id, "")

    Repo.with_tenant!(user.id, fn ->
      Repo.insert_all(
        Folder,
        [
          Map.new(
            [
              id: id,
              user_id: user.id,
              vault_id: vault.id,
              name_ciphertext: ct,
              name_nonce: nonce,
              dek_version: Crypto.row_version_aad_bound()
            ] ++ Folder.name_keys(fk, "", nonce)
          )
        ],
        on_conflict: :nothing
      )
    end)

    Repo.query!("UPDATE notes SET folder_ref_id = $1 WHERE id = ANY($2)", [
      Ecto.UUID.dump!(id),
      Enum.map(note_ids, &Ecto.UUID.dump!/1)
    ])

    id
  end

  @doc "`folder_ref_id` of a `notes` / `attachments` row, as a UUID string (nil = none)."
  def ref(table, id) when table in ["notes", "attachments"] do
    %{rows: [[ref]]} =
      Repo.query!("SELECT folder_ref_id FROM #{table} WHERE id = $1", [Ecto.UUID.dump!(id)])

    ref && Ecto.UUID.load!(ref)
  end

  @doc "One folder row as a map (any state), or nil."
  def row(id) do
    case Repo.query!(
           "SELECT parent_id, explicit, deleted_at, delete_op_id FROM folders WHERE id = $1",
           [Ecto.UUID.dump!(id)]
         ) do
      %{rows: [[parent, explicit, deleted_at, op]]} ->
        %{
          parent_id: parent && Ecto.UUID.load!(parent),
          explicit: explicit,
          deleted_at: deleted_at,
          delete_op_id: op && Ecto.UUID.load!(op)
        }

      _ ->
        nil
    end
  end

  @doc """
  The user's LIVE folders as `path => %{id, explicit}`, names decrypted the way a
  reader will (so a wrong key or AAD fails here).
  """
  def tree(user) do
    {:ok, dek} = Crypto.get_dek(user)

    %{rows: rows} =
      Repo.query!(
        "SELECT id, parent_id, name_ciphertext, name_nonce, explicit FROM folders " <>
          "WHERE user_id = $1 AND deleted_at IS NULL",
        [Ecto.UUID.dump!(user.id)]
      )

    by_id =
      Map.new(rows, fn [id, parent, ct, nonce, explicit] ->
        id = Ecto.UUID.load!(id)
        {:ok, name} = Envelope.decrypt(ct, nonce, dek, Crypto.aad_for_row(:folders, :name, id))
        {id, %{name: name, parent: parent && Ecto.UUID.load!(parent), explicit: explicit}}
      end)

    path = fn path, id, self ->
      case by_id[id] do
        %{parent: nil, name: n} -> n
        %{parent: p, name: n} -> self.(path, p, self) <> "/" <> n
      end
    end

    Map.new(by_id, fn {id, f} -> {path.(path, id, path), %{id: id, explicit: f.explicit}} end)
  end

  @doc """
  A folder rename that writes ONE folder row and nothing else (the S5 write
  shape, `notes_cascaded = false`): its own name moves, the notes under it
  keep the old path.
  """
  def move_uncascaded!(user, folder_id, new_name) do
    alias Engram.Folders.Rows

    {:ok, dek} = Crypto.get_dek(user)
    {:ok, fk} = Crypto.dek_filter_key(user)
    {ct, nonce} = Rows.encrypt_name(dek, folder_id, new_name)

    Repo.query!(
      "UPDATE folders SET name_ciphertext = $2, name_nonce = $3, name_hmac = $4, " <>
        "notes_cascaded = false WHERE id = $1",
      [Ecto.UUID.dump!(folder_id), ct, nonce, Rows.name_hmac(fk, new_name)]
    )
  end
end
