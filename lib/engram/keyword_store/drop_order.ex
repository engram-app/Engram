defmodule Engram.KeywordStore.DropOrder do
  @moduledoc """
  The two flags that let `Engram.Workers.DropKeywordVectors` delete the stored
  keyword vectors, as the reviewed flags file holds them:

      "keyword_vector_drop": {
        "collection": "engram_notes",
        "backup": "manual-2026-12-25",
        "backup_at": "2026-12-25T21:40:00Z"
      },
      "keyword_vector_drop_confirm": "no-undo:engram_notes"

  One names what to delete and the backup taken for it, the other confirms it.
  A map with a missing, extra or malformed field is refused by the flags parser
  (`Overrides.validate/2`) and never becomes a flag.

  The backup is the operator's word: this code can only see that one is named
  and that its time is recent (`fresh_backup?/2`), not that it exists, is
  complete or restores.
  """

  alias Engram.ServiceConfig.Flags

  @max_backup_age_s 24 * 3600
  @name ~r/\A[a-z0-9_]{1,64}\z/
  @backup ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @confirm "no-undo:"

  @type t :: %{collection: String.t(), backup: String.t(), backup_at: DateTime.t()}

  @doc "Parses the order's flag value."
  @spec parse(term()) :: {:ok, t()} | :error
  def parse(%{"collection" => col, "backup" => backup, "backup_at" => at} = map)
      when map_size(map) == 3 and is_binary(col) and is_binary(backup) and is_binary(at) do
    with true <- Regex.match?(@name, col) and Regex.match?(@backup, backup),
         {:ok, at} <- Flags.parse_utc(at) do
      {:ok, %{collection: col, backup: backup, backup_at: at}}
    else
      _ -> :error
    end
  end

  def parse(_value), do: :error

  @doc "Whether `value` is a well-formed confirmation, of any collection."
  @spec confirmation?(term()) :: boolean()
  def confirmation?(@confirm <> col), do: Regex.match?(@name, col)
  def confirmation?(_value), do: false

  @doc "Whether `value` confirms `order`, or a delete in the collection named so."
  @spec confirms?(term(), t() | String.t()) :: boolean()
  def confirms?(value, %{collection: col}), do: confirms?(value, col)
  def confirms?(value, col), do: value == @confirm <> col

  @doc "Whether the named backup is at most a day old, and not from the future."
  @spec fresh_backup?(t(), DateTime.t()) :: boolean()
  def fresh_backup?(order, now), do: DateTime.diff(now, order.backup_at) in 0..@max_backup_age_s
end
