defmodule Engram.Attachments.Sniff do
  @moduledoc """
  Content sniffing for files the server pulls itself (the ChatGPT file
  import, spec `docs/superpowers/specs/2026-12-18-mcp-any-client-upload.md`
  section 8.3). Files a client seals reach us as ciphertext and are never
  sniffed; a pulled file is plaintext from a URL a prompt could have chosen,
  so its name and claimed `mime_type` are never trusted:

    * `executable?/1`: PE (`MZ`), ELF, Mach-O (all four magics and fat) and
      `#!` scripts are refused whatever the name says.
    * `text?/1`: valid UTF-8 (a code point cut by the end of the head is
      allowed) with no NUL. The text-only plan gate is applied to the type
      `effective_mime/2` derives, so a text-only plan stores text, not
      whatever claims `text/*`.
    * `effective_mime/2`: the extension's type, unless the bytes contradict
      it (PNG bytes under `.txt` are stored as `image/png`).

  Only the first #{8192} bytes are read (`head_bytes/0`). The checks are a
  few byte compares and one UTF-8 validation of 8 KiB (`:unicode`, a BIF),
  so they stay in Elixir; they are not core logic shared with a client.
  """

  @head_bytes 8192

  @doc "How many leading bytes the sniff reads."
  def head_bytes, do: @head_bytes

  @doc "Whether `head` starts like a native executable or a script."
  @spec executable?(binary()) :: boolean()
  def executable?(<<"MZ", _::binary>>), do: true
  def executable?(<<0x7F, "ELF", _::binary>>), do: true
  # Mach-O 32/64-bit, both byte orders, and the fat (universal) header.
  def executable?(<<0xFE, 0xED, 0xFA, b, _::binary>>) when b in [0xCE, 0xCF], do: true
  def executable?(<<b, 0xFA, 0xED, 0xFE, _::binary>>) when b in [0xCE, 0xCF], do: true
  def executable?(<<0xCA, 0xFE, 0xBA, 0xBE, _::binary>>), do: true
  def executable?(<<0xBE, 0xBA, 0xFE, 0xCA, _::binary>>), do: true
  def executable?(<<"#!", _::binary>>), do: true
  # A UTF-8 byte order mark before a shebang still runs on most shells.
  def executable?(<<0xEF, 0xBB, 0xBF, "#!", _::binary>>), do: true
  def executable?(_head), do: false

  @doc """
  Whether `head` is text: valid UTF-8 with no NUL. When `head` was cut at
  `head_bytes/0`, a code point split by the cut is allowed.
  """
  @spec text?(binary()) :: boolean()
  def text?(head) when is_binary(head) do
    head = binary_part(head, 0, min(byte_size(head), @head_bytes))

    not String.contains?(head, <<0>>) and
      case :unicode.characters_to_binary(head, :utf8, :utf8) do
        bin when is_binary(bin) -> true
        {:incomplete, _ok, rest} -> byte_size(head) == @head_bytes and byte_size(rest) < 4
        {:error, _ok, _rest} -> false
      end
  end

  @doc "The type `head`'s signature names, or nil when it names none."
  @spec mime(binary()) :: String.t() | nil
  def mime(<<0x89, "PNG\r\n", 0x1A, "\n", _::binary>>), do: "image/png"
  def mime(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  def mime(<<"GIF8", v, "a", _::binary>>) when v in [?7, ?9], do: "image/gif"
  def mime(<<"RIFF", _::binary-size(4), "WEBP", _::binary>>), do: "image/webp"
  def mime(<<"RIFF", _::binary-size(4), "WAVE", _::binary>>), do: "audio/wav"
  def mime(<<"%PDF-", _::binary>>), do: "application/pdf"
  def mime(<<"PK", 3, 4, _::binary>>), do: "application/zip"
  def mime(<<0x1F, 0x8B, _::binary>>), do: "application/gzip"
  def mime(<<_::binary-size(4), "ftyp", _::binary>>), do: "video/mp4"
  def mime(<<0x1A, 0x45, 0xDF, 0xA3, _::binary>>), do: "video/webm"
  def mime(<<"OggS", _::binary>>), do: "audio/ogg"
  def mime(<<"fLaC", _::binary>>), do: "audio/flac"
  def mime(<<"ID3", _::binary>>), do: "audio/mpeg"
  def mime(_head), do: nil

  @doc """
  The type to store and gate for a file whose extension implies `ext_mime`
  and whose first bytes are `head`:

    * no known signature: `ext_mime`, except a claimed text type whose bytes
      are not text, which becomes `application/octet-stream` (so the text
      gate sees what the bytes are);
    * a signature that agrees with `ext_mime` (same family, or a container
      such as zip under an `application/*` document type): `ext_mime`;
    * a signature that contradicts it: the signature's type.
  """
  @spec effective_mime(binary(), String.t()) :: String.t()
  def effective_mime(head, ext_mime) do
    case mime(head) do
      nil ->
        if text_type?(ext_mime) and not text?(head),
          do: "application/octet-stream",
          else: ext_mime

      sniffed ->
        if agrees?(sniffed, ext_mime), do: ext_mime, else: sniffed
    end
  end

  defp agrees?(same, same), do: true
  # ISO base media (`ftyp`) carries video and audio (m4a) alike.
  defp agrees?("video/mp4", ext), do: family(ext) in ["video", "audio"]
  defp agrees?("video/webm", ext), do: family(ext) in ["video", "audio"]
  # Office documents, EPUB, JAR and friends are zip containers.
  defp agrees?("application/zip", ext), do: family(ext) == "application"
  defp agrees?(sniffed, ext), do: family(sniffed) == family(ext) and family(ext) != "text"

  defp family(mime), do: mime |> String.split("/", parts: 2) |> hd()

  defp text_type?(mime), do: family(mime) == "text"
end
