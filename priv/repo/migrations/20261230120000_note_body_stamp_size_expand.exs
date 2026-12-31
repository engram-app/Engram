defmodule Engram.Repo.Migrations.NoteBodyStampSizeExpand do
  use Ecto.Migration

  @moduledoc """
  Body-once B3 (#3038). `note_body_payload_bytes/1`, which the
  `note_bodies_sizes` trigger sets `content_bytes` with, learns the stamp a
  note stored once has in `content_ct` (`Engram.Notes.BodyStamp`): 26 bytes,
  a 13-byte nonce field, a kind byte, then the payload size as 4 big-endian
  bytes. No real envelope is that short (29 bytes for empty text), so every
  existing value gives the same answer. The function is replaced in place;
  no row is written.
  """

  def up do
    execute """
    CREATE OR REPLACE FUNCTION public.note_body_payload_bytes(ct bytea) RETURNS integer
    LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
      SELECT CASE WHEN octet_length(ct) = 26
        THEN (get_byte(ct, 14) << 24) | (get_byte(ct, 15) << 16)
          | (get_byte(ct, 16) << 8) | get_byte(ct, 17)
        ELSE greatest(octet_length(ct) - 29, 0) END
    $$
    """
  end

  def down do
    execute """
    CREATE OR REPLACE FUNCTION public.note_body_payload_bytes(ct bytea) RETURNS integer
    LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
      SELECT greatest(octet_length(ct) - 29, 0)
    $$
    """
  end
end
