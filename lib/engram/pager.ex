defmodule Engram.Pager do
  @moduledoc """
  The one place a client-facing list is paged (keyset, never offset).

  * `limit/1` clamps a requested page size; the numbers live in `Engram.Batch`.
  * `encode/2` / `decode/2` make the opaque cursor: a signed term holding a
    scope (`{kind, user_id, vault_id}`) and the last row's sort key. Signed
    with the endpoint secret, so a client cannot forge a position, and bound
    to its scope, so a cursor minted for one tenant, vault or list is refused
    by any other. It carries ids and numbers only, never a path or title.
  * `keyset_gt/4` builds the `(sort, id) > (cursor_sort,
    cursor_id)` row comparison, the only form Postgres can answer as an index
    range on `(.., sort, id)`. An `OR` form walks the feed from the start.
  * `paginate/4` turns `limit + 1` fetched rows into a page and its cursor.

  Callers fetch `limit + 1` rows ordered by the unique `(sort, id)` key.

  Cursors do not expire. A keyset cursor is stateless: it names a position in
  the sort order, not a snapshot, so an old one is as valid as a fresh one
  (rows deleted or added since simply are or are not there). An expiry would
  only turn a harmless resume into a client-visible error, and the signature
  already stops forgery. Rotating `secret_key_base` invalidates every cursor,
  which is the revocation lever.
  """

  alias Engram.Batch

  @salt "engram.pager.v1"
  # A real cursor is ~150 bytes; refuse anything that is not one before
  # spending a signature check on it.
  @max_cursor_bytes 512

  @type scope :: {term(), term(), term()}

  @doc "Page size for a requested `limit` (nil, integer or numeric string)."
  @spec limit(term(), pos_integer()) :: pos_integer()
  def limit(n, default \\ Batch.page_default())

  def limit(n, _default) when is_integer(n), do: n |> max(1) |> min(Batch.page_max())

  def limit(n, default) when is_binary(n) do
    case Integer.parse(n) do
      {i, ""} -> limit(i, default)
      _ -> default
    end
  end

  def limit(_, default), do: default

  @doc """
  The `:cursor` / `:limit` options out of request params (`cursor`, `limit`),
  the limit already resolved against `default` (re-clamping it is idempotent).
  """
  @spec opts(map(), pos_integer()) :: keyword()
  def opts(params, default \\ Batch.page_default()),
    do: [cursor: params["cursor"], limit: limit(params["limit"], default)]

  @doc "`opts/2` for a REST endpoint (larger default page than MCP)."
  @spec rest_opts(map()) :: keyword()
  def rest_opts(params), do: opts(params, Batch.rest_page_default())

  @doc """
  The paging fields every paged response carries. `truncated` is true when the
  page is not the whole list, so a client that never reads `next_cursor` can
  still tell its list is incomplete.
  """
  @spec page_meta(String.t() | nil) :: %{next_cursor: String.t() | nil, truncated: boolean()}
  def page_meta(next_cursor), do: %{next_cursor: next_cursor, truncated: next_cursor != nil}

  @doc "The scope a cursor is bound to: list kind (any term, e.g. include the folder), owning user and vault."
  @spec scope(term(), map(), map()) :: scope()
  def scope(kind, user, vault), do: {kind, user.id, vault.id}

  @doc "Signs `key` (the last row's sort key) into an opaque cursor for `scope`."
  @spec encode(scope(), term()) :: String.t()
  def encode(scope, key), do: Plug.Crypto.sign(secret(), @salt, {scope, key})

  @doc """
  `{:ok, nil}` for no cursor, `{:ok, key}` for a valid one minted for `scope`,
  `{:error, :invalid_cursor}` for anything else (forged, truncated, other scope).
  """
  @spec decode(scope(), String.t() | nil) :: {:ok, term()} | {:error, :invalid_cursor}
  def decode(_scope, nil), do: {:ok, nil}
  def decode(_scope, ""), do: {:ok, nil}

  def decode(scope, cursor) when is_binary(cursor) and byte_size(cursor) <= @max_cursor_bytes do
    case Plug.Crypto.verify(secret(), @salt, cursor) do
      {:ok, {^scope, key}} -> {:ok, key}
      _ -> {:error, :invalid_cursor}
    end
  end

  def decode(_scope, _cursor), do: {:error, :invalid_cursor}

  @doc """
  Splits `rows` (fetched with `limit + 1`) into `{page, next_cursor}`.
  `next_cursor` is nil on the last page; `key_fun` maps the page's last row to
  the sort key `decode/2` hands back.
  """
  @spec paginate([term()], pos_integer(), scope(), (term() -> term())) ::
          {[term()], String.t() | nil}
  def paginate(rows, limit, scope, key_fun) do
    if length(rows) > limit do
      page = Enum.take(rows, limit)
      {page, encode(scope, key_fun.(List.last(page)))}
    else
      {rows, nil}
    end
  end

  @doc "`(sort, id) > (cursor_sort, cursor_id)` for an ascending feed; `id` is a UUID. Pass the cursor values bare: the macro pins them."
  defmacro keyset_gt(sort, id, cursor_sort, cursor_id) do
    row_gt_ast(
      sort,
      id,
      quote(do: ^unquote(cursor_sort)),
      quote(do: type(^unquote(cursor_id), Ecto.UUID))
    )
  end

  @doc "`(a, b) > (x, y)` with all four given as query expressions, so the caller pins and types its own values."
  defmacro row_gt(a, b, x, y), do: row_gt_ast(a, b, x, y)

  defp row_gt_ast(a, b, x, y) do
    quote do
      fragment("(?, ?) > (?, ?)", unquote(a), unquote(b), unquote(x), unquote(y))
    end
  end

  defp secret, do: Engram.KeyRing.secret_key_base()
end
