defmodule Engram.Notes.Name do
  @moduledoc """
  A note's or attachment's own name: the last segment of its path, extension
  kept (O(1) folder rename plan, Engram#2523, S2 expand). With `folder_ref_id`
  it is the row's whole location, so a later release derives the path from the
  folder chain plus this name instead of storing it per row.

  `keys/6` is the one place the name columns are computed. Every path writer
  calls it with the path it encrypts and that ciphertext's nonce: notes
  through `Engram.Notes`' path builder (`inject_phase_b_fields/6` and the
  folder rename cascade), attachments through `Engram.Attachments.path_attrs/4`,
  DEK rotation where it rewraps a path.

  Columns: `name_ciphertext` / `name_nonce` (AAD `aad_for_row(table, :name,
  id)`), `name_hmac` and `name_ci_hmac` (casefolded) in their own HMAC domains,
  and `name_stamp`, the source `path_nonce` plus `version/0`.

  Reader rule (S3 on): a row's name is current only while `name_stamp ==
  stamp(path_nonce)`. A writer that rewrites the path without the name (the
  previous release during a rolling deploy, a rollback, a legacy AAD rebind)
  draws a fresh path nonce, so its row stops matching. `NoteName` heals those
  rows; until then a reader decrypts the path.
  """

  alias Engram.Crypto
  alias Engram.Crypto.{Envelope, NameKeys}

  @name_domain "note-name\0"
  @ci_domain "note-name-ci\0"
  @tables [:notes, :attachments]

  @doc "The version byte every `name_stamp` ends with (`NameKeys.version/0`)."
  defdelegate version, to: NameKeys

  @doc "The stamp of a name derived from the ciphertext under `nonce` (`NameKeys.stamp/1`)."
  defdelegate stamp(nonce), to: NameKeys

  @doc """
  This build's name-writer level: every path writer stamps names. The
  capability `Engram.DataMigrations.NoteName.fleet_ready?/1` asks every
  cluster node for (`Readiness.peers_report/4`); an older build has no such
  function and counts as behind.
  """
  @spec writer_level() :: 1
  def writer_level, do: 1

  @doc "The name of `path`: its last segment."
  @spec of_path(String.t()) :: String.t()
  def of_path(path), do: path |> String.split("/") |> List.last()

  @doc "`name_hmac` of a name under a user's filter key."
  @spec hmac(binary(), String.t()) :: binary()
  def hmac(filter_key, name), do: Crypto.hmac_field(filter_key, @name_domain <> name)

  @doc """
  `name_ci_hmac`: the casefolded key two names that differ only by case share
  (Obsidian on macOS and Windows treats them as one file), the lowercasing
  `Engram.Links` uses (`NameKeys.ci_hmac/3`).
  """
  @spec ci_hmac(binary(), String.t()) :: binary()
  def ci_hmac(filter_key, name), do: NameKeys.ci_hmac(filter_key, @ci_domain, name)

  @doc """
  The name columns of the `table` row `row_id` at `path`, whose path
  ciphertext is under `path_nonce`. A keyword list to splice into the row's
  write next to its path columns. `path_nonce` nil: the row stores no path
  (release N, `Engram.Notes.PathWrites`), so the stamp is anchored on the
  name's own nonce (`NameKeys.current?/3`).
  """
  @spec keys(
          :notes | :attachments,
          <<_::256>>,
          binary(),
          Ecto.UUID.t(),
          String.t(),
          binary() | nil
        ) :: keyword()
  def keys(table, dek, filter_key, row_id, path, path_nonce) when table in @tables do
    name = of_path(path)
    {ct, nonce} = Envelope.encrypt(name, dek, Crypto.aad_for_row(table, :name, row_id))

    [
      name_ciphertext: ct,
      name_nonce: nonce,
      name_hmac: hmac(filter_key, name),
      name_ci_hmac: ci_hmac(filter_key, name),
      name_stamp: NameKeys.stamp(path_nonce || nonce)
    ]
  end

  @doc "Decrypts a stored name of the `table` row `row_id`."
  @spec decrypt(:notes | :attachments, <<_::256>>, Ecto.UUID.t(), binary(), binary()) ::
          {:ok, String.t()} | :error
  def decrypt(table, dek, row_id, ciphertext, nonce) when table in @tables,
    do: Envelope.decrypt(ciphertext, nonce, dek, Crypto.aad_for_row(table, :name, row_id))
end
