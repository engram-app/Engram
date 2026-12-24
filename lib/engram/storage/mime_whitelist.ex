defmodule Engram.Storage.MimeWhitelist do
  @moduledoc """
  Attachment gate: any file type is accepted EXCEPT double-click executables.

  The check is on the file's extension (what the OS opens), not the claimed
  `mime_type`, which a client can set to anything. A header-illegal `mime_type`
  is refused outright (`:invalid_mime`) because it is stored verbatim and would
  500 on every read.

  Self-host operators can bypass the extension blocklist (`ATTACHMENT_MIME_BYPASS=true`);
  a header-illegal `mime_type` is refused even then.
  See `docs/context/attachment-mime-whitelist.md`.
  """

  # Double-click executables only; never source languages (.js, .py).
  @blocked_extensions ~w(
    .exe .dll .com .scr .bat .cmd .vbs .vbe .ps1 .psm1 .msi .msp
    .app .dmg .pkg .deb .rpm .apk .ipa
    .jar .class
    .sh .bash .zsh .fish .so .dylib
    .lnk .reg .hta .cpl .gadget
    .iso
    .msix .msixbundle .appx .appxbundle .appimage .run .xpi .crx
    .pif .wsf .wsh .jse .msc .scf .url .application .appref-ms .settingcontent-ms .chm
  ) |> Enum.sort()

  @doc """
  Validates an upload's claimed MIME and filename. Returns:

    * `:ok` - upload may proceed.
    * `{:error, :invalid_mime}` - MIME contains header-illegal bytes, or is
      not a single `type/subtype`. `nil` and `""` are "no claim" and pass.
    * `{:error, {:extension_not_allowed, ext}}` - extension is blocklisted.
  """
  @spec check(String.t() | nil, String.t() | nil) ::
          :ok | {:error, :invalid_mime} | {:error, {:extension_not_allowed, String.t()}}
  def check(mime, filename) do
    cond do
      # First: the bypass waives the blocklist, never header safety.
      invalid_mime?(mime) -> {:error, :invalid_mime}
      bypass?() -> :ok
      ext = blocked_extension(filename) -> {:error, {:extension_not_allowed, ext}}
      true -> :ok
    end
  end

  @doc "Blocked extensions: sorted, lowercase, leading dot."
  @spec blocked_extensions() :: [String.t()]
  def blocked_extensions, do: @blocked_extensions

  @doc "True when ATTACHMENT_MIME_BYPASS waives the extension blocklist."
  @spec bypass?() :: boolean()
  def bypass?, do: Application.get_env(:engram, :attachment_mime_bypass, false) == true

  @doc """
  Canonical form of a `mime_type` value, for DECISIONS only.

  Strips any parameters (`; charset=utf-8`), trims surrounding whitespace and
  downcases, so `"Image/SVG+XML; charset=utf-8 "` and `"image/svg+xml"` are the
  same media type to every check.

  Callers must NOT store or serve this: the parameters are meaningful in a
  response `Content-Type` (dropping `charset` from a `text/*` response changes
  how a browser decodes it). Attachments keep the uploader's exact string and
  normalize only when deciding allow/deny and inline/download.

  Exists because those two decisions used to normalize differently. This
  module downcased only; `AttachmentsController.inline_safe?/1` also stripped
  parameters. The observable split was that `" image/svg+xml"` was rejected at
  upload while `"image/svg+xml "` was accepted and stored — same media type,
  opposite outcomes, and nothing kept the two in sync.
  """
  @spec normalize(String.t() | nil) :: String.t() | nil
  def normalize(nil), do: nil

  def normalize(mime) when is_binary(mime) do
    mime
    |> String.split(";", parts: 2)
    |> hd()
    |> String.trim()
    |> String.downcase()
  end

  @office_mimes ~w(application/msword application/vnd.ms-excel application/vnd.ms-powerpoint
                   application/rtf application/epub+zip)

  @doc """
  A bounded metric label for a mime type (attachments v3 spec section 11):
  `image`, `video`, `audio`, `pdf`, `office`, `text` or `other`. Never the
  type itself, so a metric cannot carry a user's file type verbatim.
  """
  @spec mime_class(String.t() | nil) :: :image | :video | :audio | :pdf | :office | :text | :other
  def mime_class(mime) do
    case normalize(mime) do
      "image/" <> _ -> :image
      "video/" <> _ -> :video
      "audio/" <> _ -> :audio
      "text/" <> _ -> :text
      "application/pdf" -> :pdf
      "application/json" -> :text
      "application/vnd.openxmlformats-officedocument." <> _ -> :office
      "application/vnd.oasis.opendocument." <> _ -> :office
      m when m in @office_mimes -> :office
      _ -> :other
    end
  end

  # Media that is not compressed, and archives that are.
  @raw_media ~w(image/svg+xml image/bmp image/x-ms-bmp image/tiff image/x-icon
                image/vnd.microsoft.icon audio/wav audio/x-wav audio/wave audio/vnd.wave
                audio/aiff audio/x-aiff audio/midi)
  @archives ~w(application/zip application/x-zip-compressed application/gzip application/x-gzip
               application/x-7z-compressed application/vnd.rar application/x-rar-compressed
               application/x-bzip2 application/x-xz application/zstd application/epub+zip)

  @doc """
  Whether files of this type are compressed already, so deflating them again
  costs CPU and saves nothing: images, video, audio, PDF and archives.
  """
  @spec compressed?(String.t() | nil) :: boolean()
  def compressed?(mime) do
    type = normalize(mime)

    type in @archives or
      (type not in @raw_media and mime_class(type) in [:image, :video, :audio, :pdf])
  end

  @doc """
  The `Content-Type` to serve for a stored `mime_type`: the stored string
  verbatim when it is one well-formed media type, else
  `application/octet-stream`. Rows written before the single-type gate can
  still hold a list.
  """
  @spec servable(String.t() | nil) :: String.t()
  def servable(mime) when is_binary(mime) and mime != "" do
    if invalid_mime?(mime), do: "application/octet-stream", else: mime
  end

  def servable(_), do: "application/octet-stream"

  # RFC 9110 token characters, for the type and the subtype.
  @media_type ~r/\A[!#$%&'*+.^_`|~0-9a-z-]+\/[!#$%&'*+.^_`|~0-9a-z-]+\z/

  # Checked BEFORE normalizing: `String.trim/1` strips `\n`/`\r`, so normalizing
  # first would let `"application/pdf\n"` through. Mirrors Plug's
  # `validate_header_key_value!` byte set. A comma anywhere (even inside a
  # quoted parameter) is refused: Fetch's MIME extraction splits on it.
  defp invalid_mime?(""), do: false

  defp invalid_mime?(mime) when is_binary(mime) do
    String.contains?(mime, ["\n", "\r", "\0", ","]) or
      not Regex.match?(@media_type, normalize(mime))
  end

  defp invalid_mime?(_), do: false

  defp blocked_extension(nil), do: nil

  defp blocked_extension(filename) when is_binary(filename) do
    # Windows drops trailing dots and spaces on write ("evil.exe." is saved
    # as "evil.exe"), and `Path.extname("evil.exe.")` is ".".
    ext =
      filename
      |> String.replace(~r/[. ]+\z/, "")
      |> Path.extname()
      |> String.downcase()

    if ext in @blocked_extensions, do: ext, else: nil
  end

  @doc """
  Detects MIME type from the filename extension, via the `mime` library
  (Plug's own table) plus the audio types registered in `config :mime`.
  Returns `application/octet-stream` for unknown extensions.
  """
  @spec detect_mime(String.t() | nil) :: String.t()
  def detect_mime(nil), do: "application/octet-stream"

  def detect_mime(path) when is_binary(path) do
    case MIME.from_path(path) do
      # mime 2.x says text/javascript, which the text/ prefix would admit.
      # The table this replaced said application/javascript and refused it;
      # swapping in the library must not change what uploads are allowed.
      "text/javascript" -> "application/javascript"
      mime -> mime
    end
  end
end
