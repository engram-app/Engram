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
  """

  alias Engram.Attachments
  alias Engram.Attachments.Sniff

  # 1 MB as base64.
  @max_bytes 750_000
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

  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  The `content` blocks to add to the reply of `tool`: one picture, a line that
  says why there is none, or nothing when the call did not ask for one. Reads
  storage, so call it outside a transaction.
  """
  @spec blocks(String.t(), map(), map() | nil, map()) :: [map()]
  def blocks("read_notes", user, %{id: _} = vault, %{"paths" => [path]} = args)
      when is_binary(path) do
    # `json` is for programs, which take the address.
    if image?(path) and args["format"] != "json" and enabled?(),
      do: picture(user, vault, path),
      else: []
  end

  def blocks(_tool, _user, _vault, _args), do: []

  defp image?(path), do: Map.has_key?(@types, path |> Path.extname() |> String.downcase())

  defp picture(user, vault, path) do
    with {:ok, %{} = att} <- Attachments.get_attachment_meta(user, vault, path),
         true <- att.size_bytes <= @max_bytes,
         {:ok, %{content: content}} <- Attachments.load_content(user, att),
         {:ok, bytes} <- Attachments.collect(content) do
      block(bytes)
    else
      false -> [text("The picture is too large to show here. Use its download address.")]
      # No such file, or not readable now: the reply's own text says which.
      _ -> []
    end
  end

  # The type the bytes have, not the one the name claims: a client refuses the
  # whole reply when the two differ.
  defp block(bytes) do
    mime = Sniff.mime(bytes)

    if mime in Map.values(@types),
      do: [%{"type" => "image", "data" => Base.encode64(bytes), "mimeType" => mime}],
      else: [text("This file is not a picture that can be shown here.")]
  end

  defp text(text), do: %{"type" => "text", "text" => text}
end
