defmodule Engram.Notes.Utf8Backfill do
  @moduledoc """
  #739 — find (and optionally repair) note rows whose decrypted content holds
  invalid UTF-8 at rest.

  Note text is stored as AES-GCM ciphertext over a Postgres `bytea` column,
  which bypasses Postgres's UTF-8 validation. Rows written before the
  #727/#740 write-time scrub can therefore carry invalid bytes (e.g. a
  multibyte char truncated to its lead byte). Every JSON egress now scrubs at a
  boundary, so this is no longer crash-critical — but the bad bytes persist at
  rest until the row is rewritten.

  `scan/1` decrypts each note WITHOUT the read-boundary scrub (so corruption is
  visible) and counts the offenders. `scan(fix: true)` additionally re-saves
  each corrupt note through the normal write path (`Notes.upsert_note/3`),
  which scrubs the content, re-encrypts, recomputes the content hash, and
  re-embeds — leaving the row valid at rest.

  Operator-invoked only (see `mix engram.utf8_audit`); never runs on deploy.
  In a release, `Mix` is absent — call `scan/1` directly via `rpc`.

  ## Blast radius & limitations (run `scan/1` first, then decide on `--fix`)
    * **Per-repaired-note side effects.** Each `--fix` rewrite goes through
      `upsert_note`, so it enqueues an `EmbedNote` Oban job (Voyage embedding
      spend + a Qdrant write), broadcasts a `note_changed` to live sync clients
      (they see a phantom edit), and bumps the note `version`. On a large
      corpus this is a burst — run the read-only count first and size it.
    * **Memory.** Notes are streamed per tenant in batches (server-side
      cursor), so heap stays bounded regardless of corpus size. The user list
      itself (`Accounts.list_users/0`) is still loaded whole — fine for the
      foreseeable user count.
    * **Scope.** Only `content`/`title`/`folder`/`tags` corruption is detected,
      and the path is intentionally NOT scrubbed (scrubbing it would change the
      note's HMAC identity). A row corrupt only in its path is neither detected
      nor repaired, so the `corrupt` tally can stay non-zero across runs.
    * **Repairs are tagged `boundary="backfill"`**, never `:write`, so the
      sweep does not trip the `boundary="write"` "new corruption" alert.
  """

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts
  alias Engram.Crypto
  alias Engram.Logger.Metadata
  alias Engram.Notes
  alias Engram.Notes.Helpers
  alias Engram.Notes.Note
  alias Engram.Notes.NoteBody
  alias Engram.Repo
  alias Engram.Vaults

  require Logger

  @text_fields [:content, :title, :folder]
  @empty %{scanned: 0, corrupt: 0, fixed: 0}

  @type tally :: %{
          scanned: non_neg_integer(),
          corrupt: non_neg_integer(),
          fixed: non_neg_integer()
        }

  @doc """
  Scans every active user's notes for invalid UTF-8 at rest.

  Options:
    * `:fix` (boolean, default `false`) — when true, rewrite each corrupt note
      through the normal write path so it becomes valid at rest.

  Returns a `%{scanned:, corrupt:, fixed:}` tally.
  """
  @spec scan(keyword()) :: tally()
  def scan(opts \\ []) do
    fix? = Keyword.get(opts, :fix, false)

    Accounts.list_users()
    |> Enum.reduce(@empty, fn user, acc -> scan_user(user, fix?, acc) end)
  end

  # Notes are streamed in batches (server-side cursor) rather than loaded all at
  # once, so a user with a large corpus can't blow the heap. The cursor runs on
  # a transaction snapshot, so the per-note `--fix` writes (same transaction)
  # don't perturb it or get re-scanned.
  @stream_batch 200

  defp scan_user(user, fix?, acc) do
    case Crypto.ensure_user_dek(user) do
      {:ok, user} ->
        {:ok, acc} =
          Repo.with_tenant(user.id, fn ->
            # kind == "note" only: folder markers carry no content to scrub.
            from(n in Note, where: n.user_id == ^user.id and n.kind == "note")
            |> NoteBody.select_note()
            |> Repo.stream(max_rows: @stream_batch)
            |> Enum.reduce(acc, fn note, acc -> scan_note(user, note, fix?, acc) end)
          end)

        acc

      {:error, _} ->
        acc
    end
  end

  defp scan_note(user, note, fix?, acc) do
    acc = bump(acc, :scanned)

    case Crypto.decrypt_note_fields_unscrubbed(note, user) do
      {:ok, decrypted} ->
        # Release M: the fix re-writes by path; a keyless note has its derived one.
        decrypted = Engram.Notes.Location.with_keyless_path(user, decrypted)

        if corrupt?(decrypted) do
          acc = bump(acc, :corrupt)
          if fix?, do: fix_note(user, decrypted, acc), else: acc
        else
          acc
        end

      {:error, reason} ->
        # A decrypt failure is a different incident class (key drift/tamper),
        # not UTF-8 corruption — surface it but keep scanning.
        Logger.warning(
          "utf8_backfill: skipped undecryptable note #{note.id}: #{Metadata.safe_reason(reason)}",
          Metadata.with_category(:warning, :data, reason: "undecryptable_note")
        )

        acc
    end
  end

  defp corrupt?(%Note{} = note) do
    Enum.any?(@text_fields, fn field -> invalid?(Map.get(note, field)) end) or
      invalid_tags?(note.tags)
  end

  defp invalid?(value) when is_binary(value), do: not String.valid?(value)
  defp invalid?(_), do: false

  defp invalid_tags?(tags) when is_list(tags), do: Enum.any?(tags, &invalid?/1)
  defp invalid_tags?(_), do: false

  # Re-save through the normal write path. Two deliberate choices:
  #
  #   * Pre-scrub the content here on the `:backfill` boundary (NOT `:write`),
  #     then hand already-valid content to upsert_note. upsert_note re-scrubs on
  #     `:write`, but valid input fast-paths with no emission — so the repair
  #     never ticks `boundary="write"` and never trips the "new corruption from
  #     a buggy client" alert that fires on that series.
  #   * We do NOT scrub the path: that would change the note's identity (path →
  #     a different HMAC) and create a new row instead of updating this one.
  #     Corruption lives in the content; title/folder/tags are re-derived from
  #     the scrubbed content by upsert.
  defp fix_note(user, %Note{} = decrypted, acc) do
    with {:ok, vault} <- Vaults.get_vault(user, decrypted.vault_id),
         # force: the #741 scenario is corrupt TAGS under byte-identical
         # content — without it the idempotent-upsert short-circuit would
         # skip the rewrite and never re-derive the tags.
         {:ok, _note} <-
           Notes.upsert_note(
             user,
             vault,
             %{
               "path" => decrypted.path,
               "content" => Helpers.scrub_utf8(decrypted.content || "", :backfill),
               "mtime" => Engram.FileTime.mtime(decrypted)
             },
             force: true,
             # Scrubs stored bytes; an opaque canvas row must not be refused.
             keep_opaque_canvas: true,
             actor: "maintenance"
           ) do
      bump(acc, :fixed)
    else
      other ->
        # `inspect(other)` here rendered whatever the `with` rejected, and one
        # of those shapes is `{:error, :version_conflict, %Note{}}` — a struct
        # whose `:content` field is the note body. One conflicting backfill row
        # put a user's note into CloudWatch.
        Logger.warning(
          "utf8_backfill: failed to rewrite note #{decrypted.id}: #{format_reason(other)}",
          Metadata.with_category(:warning, :data, reason: "rewrite_failed")
        )

        acc
    end
  end

  defp bump(acc, key), do: Map.update!(acc, key, &(&1 + 1))

  # The version_conflict tuple hands back the whole `%Note{}`, whose :content
  # field is the note body. Drop it to the bare label.
  #
  # The catch-all renders everything else, and `upsert_note/4` CAN return
  # `{:error, %Ecto.Changeset{}}` (notes.ex:570, :746, validate_path/1). That
  # is not a plaintext leak today, but only because of two things this module
  # does not own: Ecto's Inspect impl prints `data` as `#Engram.Notes.Note<>`
  # rather than expanding it, and `Note.changeset/2`'s cast list excludes the
  # virtual :content/:title/:path. Add :content to that cast list and plaintext
  # comes back through here. The test below is what would catch that.
  #
  # (An earlier version of this comment claimed dialyzer had proved changesets
  # unreachable. It had not — it only rejected a clause ORDER. Wrong, and
  # recorded here so it is not re-derived.)
  # Public only so a test can exercise it. Round 5 reverted this function
  # entirely and the whole "note content cannot reach the backfill's failure
  # log" block stayed green — every assertion in it measured Ecto's Inspect
  # impl and the cast list, and nothing called this.
  @doc false
  def format_reason({:error, :version_conflict, _note}), do: "version_conflict"
  def format_reason(other), do: inspect(other)
end
