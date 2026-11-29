defmodule Engram.Crypto.PathCrypto do
  @moduledoc """
  AAD-bound path decryption, shared by every controller that renders
  cleartext paths from `path_ciphertext`.

  Extracted from SyncController so the manifest and the vault-tree read
  cannot drift on AAD binding: rows with `dek_version >= 2` bind to
  "notes:path:<id>" / "attachments:path:<id>", and legacy v1 rows decrypt
  with empty AAD. Getting that wrong on one caller and not the other is a
  silent decrypt failure at best.
  """

  alias Engram.Crypto
  alias Engram.Crypto.Envelope

  @doc """
  The paths a whole-vault listing serves for `rows`
  (`[{raw_id, dek_version, ct, nonce}]`, aligned with `ids`): a row in
  `shown` (`Engram.Notes.Location.listing_paths/2`, its derived path) is
  served at it and its path ciphertext is never decrypted; every other row
  with a path ciphertext is decrypted in ONE native call
  (`decrypt_many!/3`). A row with neither (release N's write shape whose
  name or chain does not open, e.g. mid DEK rotation) RAISES, as a keyed
  row whose path will not decrypt does: a listing that left the note out
  would read to the plugin as a remote delete, a failed one is retried. So
  a listing pays one decrypt per row, a name's or a path's, as before
  release M.
  """
  @spec listing_paths!(atom(), [Ecto.UUID.t()], [tuple()], map(), <<_::256>>) :: [String.t()]
  def listing_paths!(table, ids, rows, shown, dek) do
    pairs = Enum.zip(ids, rows)

    keyed =
      for {id, {_, _, ct, _} = row} <- pairs,
          not is_map_key(shown, id) and is_binary(ct),
          do: {id, row}

    stored =
      Map.new(
        Enum.zip(
          Enum.map(keyed, &elem(&1, 0)),
          decrypt_many!(table, Enum.map(keyed, &elem(&1, 1)), dek)
        )
      )

    Enum.map(ids, fn id ->
      case Map.get_lazy(shown, id, fn -> stored[id] end) do
        nil -> raise "path decrypt failed — a note with no stored path has no shown path"
        path -> path
      end
    end)
  end

  @spec aad(atom(), binary(), integer() | nil) :: binary()
  def aad(table, id, dek_version) when is_integer(dek_version) and dek_version >= 2,
    do: Crypto.aad_for_row(table, :path, id)

  def aad(_table, _id, _v), do: <<>>

  @doc """
  Batch `decrypt!/4` over `[{raw_id, dek_version, ct, nonce}]`, same AAD
  rule as `aad/3`, one native call. Raises like `decrypt!/4`.
  """
  @spec decrypt_many!(atom(), [{<<_::128>>, integer() | nil, binary(), binary()}], <<_::256>>) ::
          [binary()]
  def decrypt_many!(table, rows, dek) do
    bound = Crypto.row_version_aad_bound()

    fields =
      Enum.map(rows, fn {raw_id, v, ct, nonce} ->
        {raw_id, is_integer(v) and v >= bound, ct, nonce}
      end)

    case Envelope.decrypt_many(dek, Crypto.aad_prefix(table, :path), fields) do
      {:ok, paths} -> paths
      :error -> raise "path decrypt failed — possible data corruption"
    end
  end

  @spec decrypt!(binary(), binary(), <<_::256>>, binary()) :: binary()
  def decrypt!(ciphertext, nonce, dek, aad) do
    case Envelope.decrypt(ciphertext, nonce, dek, aad) do
      {:ok, path} -> path
      :error -> raise "path decrypt failed — possible data corruption"
    end
  end
end
