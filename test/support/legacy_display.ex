defmodule Engram.LegacyDisplay do
  @moduledoc """
  The retired `chunk_points.display_ct` envelope, as indexing wrote it before
  12-03: the chunk text and heading in ONE envelope bound to the point id.
  `Engram.Notes.ChunkPoint` no longer names the column (SQL phase 2, C1), so
  tests seed and read it by table name. The boot step
  `Engram.Release.DisplayContract` drops it, so a test database has no such
  column; a boot that refused the drop still does. `column!/1` puts a test on
  that shape.
  """
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Repo

  @doc """
  `setup {Engram.LegacyDisplay, :column!}`: the column as it was before the
  drop, in the test's own transaction. It locks `chunk_points` until the
  test ends: sync suites only.
  """
  def column!(_context) do
    [column | _] = restore_statements()
    Repo.query!(column)
    :ok
  end

  @doc "The drop migration's own `down` statements."
  def restore_statements do
    Engram.MigrationFile.load!("20270101120100_drop_chunk_points_display_ct_drops.exs").restore_statements()
  end

  @doc "The envelope the old writer sealed: `<<nonce_len::8, nonce, ct>>`."
  @spec envelope(binary(), term(), <<_::256>>, Ecto.UUID.t()) :: binary()
  def envelope(text, heading, <<_::256>> = dek, point_id) do
    plaintext = Jason.encode!(%{"h" => heading, "t" => text})

    {ct, nonce} =
      Envelope.encrypt(plaintext, dek, Crypto.aad_for_row(:chunks, :display, point_id))

    <<byte_size(nonce)::8, nonce::binary, ct::binary>>
  end

  @doc "Sets a row's `display_ct` (any bytes) by table name, in the tenant."
  @spec seal!(Ecto.UUID.t(), Ecto.UUID.t(), binary() | nil) :: :ok
  def seal!(user_id, point_id, ct) do
    {:ok, %{num_rows: 1}} =
      Repo.with_tenant(user_id, fn ->
        Repo.query!("UPDATE chunk_points SET display_ct = $1 WHERE point_id = $2", [
          ct,
          Ecto.UUID.dump!(point_id)
        ])
      end)

    :ok
  end

  @doc "A row's `display_ct` bytes, by table name, in the tenant."
  @spec display_ct(Ecto.UUID.t(), Ecto.UUID.t()) :: binary() | nil
  def display_ct(user_id, point_id) do
    {:ok, %{rows: [[ct]]}} =
      Repo.with_tenant(user_id, fn ->
        Repo.query!("SELECT display_ct FROM chunk_points WHERE point_id = $1", [
          Ecto.UUID.dump!(point_id)
        ])
      end)

    ct
  end
end
