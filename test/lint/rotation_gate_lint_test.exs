defmodule Engram.RotationGateLintTest do
  @moduledoc """
  `RotationGate.check/1` and `check_user/1` say nothing about a rotation that
  starts right after them. A module that relies on one of them alone must be
  listed here with what does protect its writes (#3198); otherwise wrap the
  work in `RotationGate.run/1`.

  The writes themselves are watched by `Engram.SealedWriteProbe`.
  """
  use ExUnit.Case, async: true

  alias Engram.SealedWriteProbe
  alias Engram.Test.SourceLint

  @lib_dir Path.expand("../../lib", __DIR__)

  @check_only %{
    "engram/accounts/export/contents.ex" => "reads only; checked again for every page",
    "engram/attachments.ex" => "row lock on the user until commit, and dek_version compared",
    "engram/attachments/verify.ex" => "each row through Attachments.rotation_gate/3",
    "engram/crypto.ex" => "walk_dek/1: BackfillNoteNames compares each row it writes",
    "engram/data_migrations/folder_table.ex" => "row lock on the user until commit",
    "engram/notes.ex" => "early answer inside a gated request or channel message",
    "engram/notes/body_stamp_backfill.ex" =>
      "says why a note did not open; the write compares the envelopes it read",
    "engram/notes/crdt_transport.ex" =>
      "says why the room refused the append, which CrdtPersistence gates",
    "engram/notes/drifted_body.ex" => "row lock on the user until commit",
    "engram/notes/unreadable.ex" => "reads only, with a row lock on the user",
    "engram/workers/account_export.ex" => "writes only its own unsealed row",
    "engram/workers/backfill_crdt_head.ex" =>
      "writes crdt_head, which is neither sealed nor keyed",
    "engram/workers/backfill_link_keys.ex" => "compares the ciphertext the key came from",
    "engram/workers/checkpoint_note.ex" => "CrdtCheckpoint gates the write",
    "engram/workers/reconcile_keyword_index.ex" => "search index, repaired after a rotation",
    "engram/workers/reconcile_note_payloads.ex" => "search index, repaired after a rotation",
    "engram/workers/reencode_envelopes.ex" => "compares the envelope it read",
    "engram/workers/refresh_keyword_vectors.ex" => "search index, repaired after a rotation",
    "engram/workers/release_index_entries.ex" => "Identity gates the write",
    "engram/workers/rotation_text_guard.ex" => "belongs to the rotation",
    "engram/workers/settle_index_entries.ex" => "Identity gates the write",
    "engram_web/channel_gate.ex" => "join only; each message that writes is gated"
  }

  test "a check for a running rotation is never a write's only protection" do
    alone =
      for path <- SourceLint.walk_ex_files(@lib_dir),
          file = Path.relative_to(path, @lib_dir),
          file != "engram/crypto/rotation_gate.ex",
          code = code(path),
          code =~ ~r/RotationGate\.check(_user)?\(/,
          not (code =~ ~r/RotationGate\.(run|run_job|gated)\(/ or code =~ "gate_request("),
          do: file

    assert Enum.sort(alone) == @check_only |> Map.keys() |> Enum.sort()
  end

  test "the probe sees a sealed column that is set, not one that is compared" do
    assert SealedWriteProbe.sealed_write?(~s|UPDATE "note_bodies" AS n0 SET "content_ct" = $1|)
    assert SealedWriteProbe.sealed_write?(~s|INSERT INTO "note_attrs" ("note_id","h") VALUES|)

    refute SealedWriteProbe.sealed_write?(
             ~s|UPDATE "notes" AS n0 SET "seq" = $1 WHERE (n0."path_hmac" = $2)|
           )

    refute SealedWriteProbe.sealed_write?(~s|SELECT n0."path_nonce" FROM "notes" AS n0|)

    # Raw SQL quotes nothing: one of each shape in lib/.
    assert SealedWriteProbe.sealed_write?(
             "INSERT INTO crdt_update_log (id, note_id, update_ciphertext)\nVALUES ($1, $2, $3)"
           )

    assert SealedWriteProbe.sealed_write?(
             "UPDATE attachments AS a\nSET path_hmac = v.h\nFROM v\nWHERE a.id = v.id"
           )

    assert SealedWriteProbe.sealed_write?(
             "WITH l AS (UPDATE vaults SET seq = 1 WHERE id = $1) UPDATE note_bodies SET content_ct = $2"
           )

    refute SealedWriteProbe.sealed_write?(
             "UPDATE notes n SET seq = 1\nWHERE n.path_hmac = $1\nRETURNING n.path_nonce"
           )

    refute SealedWriteProbe.sealed_write?(
             "WITH n AS (SELECT path_nonce FROM notes FOR UPDATE) SELECT 1 FROM n"
           )

    # The CTE reads a sealed column, the write sets none.
    refute SealedWriteProbe.sealed_write?(
             ~s|WITH "c" AS (SELECT n."content_nonce" FROM "notes" AS n) UPDATE "notes" AS n0 SET "seq" = $1|
           )
  end

  defp code(path),
    do:
      path
      |> File.stream!()
      |> Enum.reject(&SourceLint.commented?/1)
      |> Enum.join()
end
