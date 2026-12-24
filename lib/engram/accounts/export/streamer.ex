defmodule Engram.Accounts.Export.Streamer do
  @moduledoc """
  Writes one zip per vault of an export (`Contents` names what goes in, `Store`
  puts it away) and returns the entries the `account_exports` row records.

  Storage keys are built from ids only, never a vault or file name: a key ends
  up in plaintext on the row, in URLs and in access logs.

  A vault with no notes and no files gets no zip (MinIO refuses to complete an
  upload of zero bytes), so an account holding nothing ends with no archives.

  Not tied to one attempt: `save` is told about every upload it opens and every
  zip it finishes, so a restarted job can drop the first and skip the second.
  """

  import Ecto.Query

  alias Engram.Accounts.Export.Contents
  alias Engram.Accounts.Export.InterruptedError
  alias Engram.Accounts.Export.Schema
  alias Engram.Accounts.Export.Store
  alias Engram.Attachments
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Vaults.Vault

  # Past either of these a zip needs the zip64 layout, which some older
  # unpackers refuse. So it is used only when the vault may get there: an
  # estimate with room to spare, and a hard stop (`checked/2`) should a plain
  # zip outgrow it anyway.
  @zip64_bytes 3_000_000_000
  @zip64_entries 60_000
  @plain_max_bytes 4_200_000_000
  # Stored note text is compressed; plaintext is never this many times larger
  # in practice, and `checked/2` holds if it is.
  @note_growth 20

  @doc """
  Zips every live vault of `export` that `export.s3_keys` does not hold yet.
  Returns all archives, the earlier ones included, and their total size.

  Options: `save` (called with `%{s3_keys: _, s3_upload_ids: _}` after each
  change), `check` (called before each part is sent; raises to stop), `last?`
  (see `Contents`), `zip64` (true forces the large layout).
  """
  # No `@spec`: `Repo.with_tenant!/2` returns `any()`, so a spec of the real
  # shape is reported as `invalid_contract` (`:underspecs`).
  def run(%Schema{} = export, opts) do
    done = export.s3_keys || []
    vault_ids = vault_ids(export.user_id) -- Enum.map(done, & &1["vault_id"])
    archives = Enum.reduce(vault_ids, done, &zip_vault(export, &1, &2, opts))
    {:ok, archives, archives |> Enum.map(& &1["size_bytes"]) |> Enum.sum()}
  end

  defp vault_ids(user_id) do
    Repo.with_tenant!(user_id, fn ->
      Repo.all(
        from(v in Vault,
          where: v.user_id == ^user_id and is_nil(v.deleted_at),
          order_by: v.id,
          select: v.id
        )
      )
    end)
  end

  defp zip_vault(export, vault_id, done, opts) do
    contents = Contents.open(export.user_id, vault_id, last?: opts[:last?] == true)

    try do
      if Contents.count(contents) == 0,
        do: done,
        else: done ++ [write_zip(export, vault_id, done, contents, opts)]
    after
      Contents.close(contents)
    end
  end

  defp write_zip(export, vault_id, done, contents, opts) do
    save = Keyword.get(opts, :save, fn _ -> :ok end)
    check = Keyword.get(opts, :check, fn -> :ok end)
    zip64? = opts[:zip64] == true or zip64?(export.user_id, vault_id, contents)

    {writer, upload} = Store.open(Storage.export_key(export.user_id, export.id, vault_id, 1, 1))

    try do
      save.(%{s3_keys: done, s3_upload_ids: [upload]})

      archive =
        contents
        |> Contents.entries()
        |> Zstream.zip(zip64: zip64?)
        |> Enum.reduce(writer, &(&2 |> Store.write(&1, check) |> checked(zip64?)))
        |> Store.finish()
        |> Map.merge(%{
          "vault_id" => vault_id,
          # The archive's number within the export, what a download asks for.
          "part" => length(done) + 1,
          # Archives per vault: always one.
          "of" => 1,
          "warnings" => Contents.warning_count(contents)
        })

      save.(%{s3_keys: done ++ [archive], s3_upload_ids: []})
      archive
    rescue
      e ->
        _ = Store.abort(upload)
        reraise e, __STACKTRACE__
    end
  end

  defp checked(writer, true), do: writer

  defp checked(writer, false) do
    if Store.written(writer) > @plain_max_bytes, do: raise(InterruptedError, reason: :needs_zip64)
    writer
  end

  defp zip64?(user_id, vault_id, contents) do
    Contents.count(contents) > @zip64_entries or
      estimated_bytes(user_id, vault_id) > @zip64_bytes
  end

  defp estimated_bytes(user_id, vault_id) do
    Repo.with_tenant!(user_id, fn ->
      files =
        Repo.aggregate(Attachments.scoped_live(%{id: user_id}, vault_id), :sum, :size_bytes) || 0

      notes =
        Repo.one(
          from(n in Engram.Notes.scoped_live(%{id: user_id}, vault_id),
            join: b in Engram.Notes.NoteBody,
            on: b.note_id == n.id,
            select: sum(b.content_bytes)
          )
        ) || 0

      to_integer(files) + @note_growth * to_integer(notes)
    end)
  end

  defp to_integer(%Decimal{} = d), do: Decimal.to_integer(d)
  defp to_integer(n), do: n
end
