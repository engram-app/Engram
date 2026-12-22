defmodule Engram.Notes.BodyStamp do
  @moduledoc """
  What `note_bodies.content_ct` holds for a note whose text is stored once,
  in its CRDT state (body-once B3, #3038; `Engram.Notes.BodyWrite` decides):
  the usual nonce field, then this short stamp where the ciphertext would be.

      <<kind::8, bytes::32, salt::binary-8>>

  `kind` is the derive kind (1 markdown, 2 canvas), so a read needs no path.
  `bytes` is the payload the ciphertext would have stored, which the
  `note_bodies_sizes` trigger copies to `content_bytes`
  (`note_body_payload_bytes/1`, migration 20261221180000), so page budgets
  and size metrics keep working. `salt` is the tail of the row's fresh
  content nonce: two stamps are never equal, so an Ecto changeset always
  sees the new one as a change.

  Why not NULL: a NULL body reads as "not selected" (content nil, a blank
  note), in this release and in 0.119, the B2 release. A stamp is shorter
  than the 16-byte AEAD tag, so a release that tries to decrypt it gets an
  error, never old or blank text, and 0.119 with `body_from_state` on
  derives the right text.
  """

  alias Engram.Crypto.Envelope

  @kinds %{text: 1, canvas: 2}
  @tags Map.new(@kinds, fn {kind, tag} -> {tag, kind} end)
  @salt 8
  @nonce_field 13

  @doc "The stamp for a `kind` note whose content ciphertext was `ct` under `nonce`."
  @spec new(:text | :canvas, binary(), binary()) :: binary()
  def new(kind, ct, nonce) when byte_size(nonce) >= @salt do
    payload = max(byte_size(ct) - Envelope.tag_bytes(), 0)

    <<Map.fetch!(@kinds, kind)::8, payload::32,
      binary_part(nonce, byte_size(nonce), -@salt)::binary>>
  end

  @doc "`{:ok, kind, payload_bytes}` for a stamp, `:error` for anything else."
  @spec decode(term()) :: {:ok, :text | :canvas, non_neg_integer()} | :error
  def decode(<<tag::8, payload::32, _salt::binary-size(@salt)>>) when is_map_key(@tags, tag),
    do: {:ok, @tags[tag], payload}

  def decode(_), do: :error

  @doc "Whether a loaded `content_ciphertext` is a stamp: the text is only in the state."
  @spec stamped?(term()) :: boolean()
  def stamped?(ct), do: decode(ct) != :error

  @doc """
  The ciphertext bytes a loaded body has, or had when it is a stamp; 0 for
  nil. For estimates that take a size from the ciphertext.
  """
  @spec stored_bytes(binary() | nil) :: non_neg_integer()
  def stored_bytes(nil), do: 0

  def stored_bytes(ct) do
    case decode(ct) do
      {:ok, _kind, payload} -> payload + Envelope.tag_bytes()
      :error -> byte_size(ct)
    end
  end

  @doc """
  `octet_length(content_ct)` of a stamped row, below the 29 bytes of the
  shortest real envelope (a 13-byte nonce field and the 16-byte tag, for
  empty text), so no note body can be read as a stamp. This module defines
  the stamp for all Elixir code; only migration 20261221180000 repeats the
  length, and a test holds the two together.
  """
  # No @spec: literal body, as `Envelope.tag_bytes/0`.
  def merged_bytes, do: @nonce_field + 5 + @salt
end
