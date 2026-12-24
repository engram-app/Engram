defmodule EngramWeb.VaultTreePagesController do
  @moduledoc "The file tree in bounded reads. See `Engram.VaultTree`."
  use EngramWeb, :controller
  use OpenApiSpex.ControllerSpecs

  alias Engram.VaultTree
  alias EngramWeb.Plugs.Halt
  alias EngramWeb.Schemas

  @ok {"Tree rows", "application/json", Schemas.VaultTreePage}
  @bad {"Invalid cursor or parameter", "application/json", Schemas.MessageError}
  @busy {"Too many tree reads at once; retry after `retry-after` seconds", "application/json",
         Schemas.MessageError}

  operation(:page,
    operation_id: "vault-tree-page",
    summary: "Walk the vault tree one page at a time",
    description:
      "Every folder, note and attachment of the vault, at most 500 rows a reply. Pass `next` " <>
        "back as `cursor` until it is null, and keep the `head` of the first reply for " <>
        "`/vault/tree/changes`: rows written during the walk are left to it.",
    "x-internal": true,
    tags: ["Vaults"],
    parameters: [cursor: [in: :query, type: :string, required: false]],
    responses: [ok: @ok, bad_request: @bad, too_many_requests: @busy]
  )

  def page(conn, params) do
    with_context(conn, &VaultTree.page(&1, &2, string(params["cursor"])))
  end

  operation(:changes,
    operation_id: "vault-tree-changes",
    summary: "Tree rows changed past a sequence number, deletions included",
    description:
      "Oldest change first, at most 500 rows a reply. A deleted row is `id` and `deleted`. " <>
        "`reset` true means `since` is past the vault's head: walk the tree again.",
    "x-internal": true,
    tags: ["Vaults"],
    parameters: [
      since: [in: :query, type: :integer, required: true],
      cursor: [in: :query, type: :string, required: false]
    ],
    responses: [ok: @ok, bad_request: @bad, too_many_requests: @busy]
  )

  def changes(conn, params) do
    case Integer.parse(string(params["since"]) || "") do
      # Past bigint is no sequence number.
      {since, ""} when since >= 0 and since <= 0x7FFFFFFFFFFFFFFF ->
        with_context(conn, &VaultTree.changes(&1, &2, since, string(params["cursor"])))

      _ ->
        bad_request(conn, "invalid_since")
    end
  end

  operation(:children,
    operation_id: "vault-tree-children",
    summary: "What sits directly in the given folders",
    description:
      "One level of the tree, at most 500 rows a reply. An id that is not a live folder of " <>
        "the vault has no children. Drop a reply whose `head` is below the sequence number " <>
        "you have applied changes up to, and ask again.",
    "x-internal": true,
    tags: ["Vaults"],
    parameters: [
      ids: [
        in: :query,
        type: :string,
        required: true,
        description:
          "Folder ids separated by commas, `root` for the top level. " <>
            "At most #{VaultTree.max_children_of()}."
      ],
      cursor: [in: :query, type: :string, required: false]
    ],
    responses: [ok: @ok, bad_request: @bad, too_many_requests: @busy]
  )

  def children(conn, params) do
    case ids(string(params["ids"]) || "") do
      {:ok, ids} ->
        with_context(conn, &VaultTree.children(&1, &2, ids, string(params["cursor"])))

      :error ->
        bad_request(conn, "invalid_ids")
    end
  end

  defp ids(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, []}, fn
      "root", {:ok, acc} ->
        {:cont, {:ok, [nil | acc]}}

      id, {:ok, acc} ->
        case Ecto.UUID.cast(id) do
          {:ok, id} -> {:cont, {:ok, [id | acc]}}
          :error -> {:halt, :error}
        end
    end)
  end

  defp string(value) when is_binary(value), do: value
  defp string(_), do: nil

  defp with_context(conn, fun) do
    case fun.(conn.assigns.current_user, conn.assigns.current_vault) do
      {:ok, body} ->
        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> put_resp_content_type("application/json")
        |> send_resp(200, body)

      {:error, {:rate_limited, retry_after_ms}} ->
        Halt.rate_limited(conn, retry_after_ms)

      {:error, reason} ->
        bad_request(conn, Atom.to_string(reason))
    end
  end

  defp bad_request(conn, code), do: conn |> put_status(400) |> json(%{error: code})
end
