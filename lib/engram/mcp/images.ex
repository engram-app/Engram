defmodule Engram.MCP.Images do
  @moduledoc """
  The picture itself in a `read_notes` reply, as MCP image content, so the
  model can look at a screenshot or a scan instead of getting an address it
  often cannot open.

  One image path per call: several pictures in one reply have no names, and
  each costs the client context. The bytes go out as stored (no resizing: that
  would decode untrusted files on the web servers), so a file over
  `max_bytes/0` keeps its download address alone. Behind the `mcp_images`
  flag, default off.

  The picture is an extra on a reply that is already complete, so no failure or
  slow read here may cost the caller that reply: the read has a time limit, and
  every failure becomes a line of text.
  """

  alias Engram.Attachments
  alias Engram.Attachments.Sniff
  alias Engram.Logger.Metadata
  alias Engram.Notes.PathSanitizer

  require Logger

  # 1 MB as base64.
  @max_bytes 750_000
  # Storage retries for minutes; a client gives up long before that.
  @read_ms 5_000
  # What Claude, ChatGPT and Gemini all read. SVG is a document, not a picture.
  @types %{
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".gif" => "image/gif",
    ".webp" => "image/webp"
  }

  @spec enabled?() :: boolean()
  def enabled?, do: Engram.ServiceConfig.get(:mcp_images, false) == true

  @spec max_bytes() :: 750_000
  def max_bytes, do: @max_bytes

  @doc """
  The `content` blocks to add to the reply of `tool`: one picture, a line that
  says why there is none, or nothing when the call did not ask for one. Reads
  storage, so call it outside a transaction.
  """
  @spec blocks(String.t(), map(), map() | nil, map()) :: [map()]
  def blocks("read_notes", user, %{id: _} = vault, %{"paths" => [path]} = args)
      when is_binary(path) do
    path = PathSanitizer.sanitize(path)

    # `json` is for programs, which take the address.
    if image?(path) and args["format"] != "json" and enabled?(),
      do: picture(user, vault, path),
      else: []
  end

  def blocks(_tool, _user, _vault, _args), do: []

  defp image?(path), do: Map.has_key?(@types, path |> Path.extname() |> String.downcase())

  # Linked, so a caller that dies takes the read with it. `safe_read/3` lets no
  # failure out, so the link never carries one back.
  defp picture(user, vault, path) do
    task = Task.async(fn -> safe_read(user, vault, path) end)

    case Task.yield(task, read_ms()) || Task.shutdown(task, :brutal_kill) do
      {:ok, blocks} -> blocks
      _ -> unreadable(:timeout)
    end
  end

  defp read_ms, do: Application.get_env(:engram, :mcp_image_read_ms, @read_ms)

  defp safe_read(user, vault, path) do
    read(user, vault, path)
  catch
    _kind, reason -> unreadable(reason)
  end

  defp read(user, vault, path) do
    with {:ok, %{} = att} <- Attachments.get_attachment_meta(user, vault, path),
         true <- att.size_bytes <= @max_bytes,
         {:ok, %{content: content}} <- Attachments.load_content(user, att),
         {:ok, bytes} <- Attachments.collect(content) do
      block(bytes)
    else
      # No such file: the reply's own text says so.
      {:ok, nil} -> []
      false -> [text("The picture is too large to show here. Use its download address.")]
      {:error, reason} -> unreadable(reason)
    end
  end

  # The kind alone is logged: a raw reason can hold the row or its path.
  defp unreadable(reason) do
    Logger.warning(
      "mcp picture not read",
      Metadata.with_category(:warning, :http, reason: Engram.Telemetry.error_kind(reason))
    )

    [text("The picture could not be read now. Use its download address, or call again.")]
  end

  # The type the bytes have, not the one the name claims: a client refuses the
  # whole reply when the two differ.
  defp block(bytes) do
    mime = Sniff.mime(bytes)

    if mime in Map.values(@types),
      do: [%{"type" => "image", "data" => Engram.Native.encode64(bytes), "mimeType" => mime}],
      else: [text("This file is not a picture that can be shown here.")]
  end

  defp text(text), do: %{"type" => "text", "text" => text}
end
