defmodule Engram.MCP.ToolError do
  @moduledoc """
  The one shape of an MCP tool execution error (`isError: true`), with a
  stable machine-readable code.

  A handler returns `{:error, message}` or, when the cause is known,
  `error(code, message)`. Either way the client gets the same result:
  `content` text the model reads, ending in `(Engram error code: <code>)`,
  and the code again under `_meta["engram.page/error_code"]` for programs.
  A bare message carries `tool_error`, so EVERY failure Engram returns is
  tagged, which is how a client tells ours from its own safety refusals
  (user feedback 2026-10-24, ChatGPT).

  Not `structuredContent`: a client validates that against the tool's
  `outputSchema` even on an error result, and an error object would fail it.

  A plan-limit refusal (`limit_refusal/2`) also carries the limit's key under
  `_meta["engram.page/limit_key"]`, the MCP twin of the REST 402's
  `limit_key`, so a client tells "upgrade" from "try again later" without
  parsing text the model relays to the user.

  Codes are a public contract. Add one here; never rename one. Each has the
  line the public docs show for it: `mix engram.mcp.tools_json` puts them in
  the snapshot the marketing site's tools page is generated from.
  """

  # {code, what it means, what to do}, in the order the docs list them.
  @docs [
    {:invalid_arguments, "An argument is missing, unknown or out of range.", "Fix it and retry."},
    {:vault_required, "The connection has several vaults and none was named.",
     "Pass `vault_id`."},
    {:vault_not_found, "No vault you can use matches.", "Call `list_vaults` and use the ID."},
    {:vault_ambiguous, "More than one vault matches the name.",
     "Call `list_vaults` and use the ID."},
    {:vault_read_only, "The connection has only Read access to this vault.",
     "Change it under **Settings → Connections**."},
    {:note_not_found, "No note has this path.", "Check the path."},
    {:attachment_not_found, "No attachment has this path.", "Check the path."},
    {:folder_not_found, "No folder has this path.", "Check the path."},
    {:section_not_found, "The note has no such heading.", "Read the note's outline."},
    {:path_conflict, "The path is taken. Nothing was overwritten.", "Choose another path."},
    {:version_conflict,
     "The note changed since it was read, or `base_hash` is missing. Nothing was written.",
     "Read it again and retry."},
    {:invalid_path, "The path is empty or not allowed.", "Fix it and retry."},
    {:note_path, "`.md` and `.canvas` files are notes, not attachments.", "Use a note tool."},
    {:invalid_canvas, "The text is not a valid canvas.", "Fix it and retry."},
    {:invalid_cursor, "The `cursor` is not one this call returned.",
     "Repeat the call without it."},
    {:note_too_large, "The note is over the size limit.", "Split it."},
    {:notes_cap_exceeded, "The plan's note limit is reached.", "Delete notes to add more."},
    {:folders_cap_exceeded, "The vault is at the plan's folder limit.",
     "Use a folder it already has, or delete one."},
    {:attachment_preparing, "The file's download copy is still being made.",
     "Retry after the wait in the message."},
    {:note_state_drift,
     "The note's saved sync state is inconsistent, so nothing can write it until it is repaired.",
     "Do not retry. Contact support."},
    {:folder_unavailable, "The folder cannot be moved right now.", "Try again later."},
    {:rate_limited, "A limit was reached. The message says when to retry.", "Wait."},
    {:tool_error, "Anything else.", "Read the message."}
  ]

  @codes Enum.map(@docs, &elem(&1, 0))

  @meta_key "engram.page/error_code"
  @limit_key_meta "engram.page/limit_key"
  @retry_after_meta "engram.page/retry_after_s"

  @type code ::
          :vault_not_found
          | :vault_required
          | :vault_ambiguous
          | :vault_read_only
          | :path_conflict
          | :version_conflict
          | :invalid_path
          | :invalid_arguments
          | :note_not_found
          | :note_too_large
          | :notes_cap_exceeded
          | :folders_cap_exceeded
          | :rate_limited
          | :tool_error
          | :attachment_not_found
          | :section_not_found
          | :folder_not_found
          | :note_state_drift
          | :folder_unavailable
          | :invalid_canvas
          | :note_path
          | :invalid_cursor
          | :attachment_preparing
  @type meta :: %{String.t() => String.t() | [String.t()]}
  @type busy :: {:rate_limited, String.t(), %{String.t() => integer()}}
  @type preparing :: {:attachment_preparing, String.t(), %{String.t() => integer()}}
  @type t ::
          String.t() | {code(), String.t()} | {code(), String.t(), meta()} | busy() | preparing()
  @type result :: %{
          required(String.t()) => boolean() | [map(), ...] | map()
        }

  @spec codes() :: [code(), ...]
  def codes, do: @codes

  @doc "Every code with its line in the public docs."
  @spec docs() :: [%{code: code(), meaning: String.t(), action: String.t()}, ...]
  def docs do
    for {code, meaning, action} <- @docs, do: %{code: code, meaning: meaning, action: action}
  end

  @spec error(code(), String.t()) :: {:error, {code(), String.t()}}
  def error(code, message) when code in @codes and is_binary(message),
    do: {:error, {code, message}}

  @doc """
  A plan-limit refusal: `rate_limited`, plus the limit's key in `_meta` so a
  program can route on it. `limit_key` names the meter, the same string the
  REST 402 puts in its `limit_key`.
  """
  @spec limit_refusal(atom(), String.t()) :: {:error, {:rate_limited, String.t(), meta()}}
  def limit_refusal(limit_key, message) when is_atom(limit_key) and is_binary(message),
    do: {:error, {:rate_limited, message, %{@limit_key_meta => Atom.to_string(limit_key)}}}

  @doc """
  Load that clears on its own: `rate_limited`, `message` ending in when to
  retry, and the same wait in `_meta` for a program.
  """
  @spec busy(String.t()) :: busy()
  def busy(message) when is_binary(message) do
    retry_s = EngramWeb.Plugs.RetryAfter.busy_seconds()

    {:rate_limited, "#{message}, then retry in #{retry_s} seconds.",
     %{@retry_after_meta => retry_s}}
  end

  @doc """
  A download copy still being made: `message`, and the wait in `_meta`. An
  error, not a result with another shape: a client that listed the tool
  before would refuse a result without its `url`.
  """
  @spec preparing(String.t(), pos_integer()) ::
          {:error, {:attachment_preparing, String.t(), %{String.t() => integer()}}}
  def preparing(message, retry_s) when is_binary(message) and is_integer(retry_s),
    do: {:error, {:attachment_preparing, message, %{@retry_after_meta => retry_s}}}

  @doc "The `CallToolResult` map for an error."
  @spec result(t()) :: result()
  def result({code, message}) when is_binary(message), do: result({code, message, %{}})

  # The code key is set last, so extra meta can never relabel the error.
  def result({code, message, meta}) when code in @codes and is_binary(message) and is_map(meta) do
    %{
      "content" => [
        %{"type" => "text", "text" => "Error: #{message}\n(Engram error code: #{code})"}
      ],
      "isError" => true,
      "_meta" => Map.put(meta, @meta_key, Atom.to_string(code))
    }
  end

  # An unknown code (a typo past `error/2`) must not turn a refusal into a
  # crash that loses the message: it degrades to the catch-all code.
  def result({_unknown, message, meta}) when is_binary(message) and is_map(meta),
    do: result({:tool_error, message, meta})

  def result(message) when is_binary(message), do: result({:tool_error, message})

  @doc "The code a `result/1` map carries."
  @spec result_code(result()) :: String.t()
  def result_code(%{"_meta" => %{@meta_key => code}}), do: code

  @doc "The human-readable message, without the code."
  @spec message(t()) :: String.t()
  def message({_code, message}), do: message
  def message({_code, message, _meta}), do: message
  def message(message) when is_binary(message), do: message
end
