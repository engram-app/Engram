defmodule Engram.Notes.FieldCatalog do
  @moduledoc """
  Every frontmatter field a vault uses, so search can ask "what fields do I
  have to work with?" (MCP `list_fields`, `GET /api/fields`). Each field
  gives its name (the key a `search_notes` `fields` filter takes), its value
  kinds, how many live notes carry it, whether a note holds a list of values,
  the number/date range, and the 50 most used exact values with counts.

  Derived on read from `note_attrs` (written by the v5 indexing pass) and the
  per-user `frontmatter_keys` dictionary; nothing is counted on write. Two
  queries, each an index-only scan of the partial `(vault_id, key_id, h|n|d)`
  indexes (they INCLUDE `note_id` and the RLS column `user_id`). Names are
  decrypted from the dictionary (user-added keys) or come from the reserved
  map (named fields). A string value is stored only as an HMAC, so its text
  comes from one sample note's frontmatter, decrypted; a value that note no
  longer holds (edited since the pass) is left out.

  Cached per vault and user (`:field_catalog`), stamped with the vault's
  `change_seq`: a note write moves the seq, so a stale entry is never served
  (and is replaced, not kept beside the new one). The index pass and the DEK
  rotation, which rewrite `note_attrs` without moving the seq, evict the
  vault (`evict/1`). A catalog built while a decrypt failed is not cached.

  Reads run under the caller's tenant, and decryption uses only the caller's
  DEK. Names and values are never logged.
  """

  import Ecto.Query

  alias Engram.Backfill.IdWindows
  alias Engram.Cache
  alias Engram.Crypto
  alias Engram.Logger.DecryptFailure
  alias Engram.Notes
  alias Engram.Notes.Frontmatter
  alias Engram.Notes.FrontmatterKey
  alias Engram.Notes.FrontmatterKeys
  alias Engram.Notes.NoteBody
  alias Engram.Notes.OkfFields
  alias Engram.Repo
  alias Engram.Vaults.Vault
  alias Engram.Vector.FilterId

  @top_values 50
  @samples_at_once 20
  @day 86_400

  @type field :: %{
          name: String.t(),
          kinds: [String.t()],
          list: boolean(),
          note_count: non_neg_integer(),
          number_range: %{min: float(), max: float()} | nil,
          date_range: %{min: String.t(), max: String.t()} | nil,
          values: [%{value: String.t(), count: pos_integer()}]
        }

  # One row per key: kinds present, live notes, rows (more rows than notes =
  # some note holds a list), and the n/d ranges. Each branch reads one
  # partial index.
  @stats_sql """
  SELECT a.key_id, bool_or(a.kind = 'h'), bool_or(a.kind = 'n'), bool_or(a.kind = 'd'),
         count(DISTINCT a.note_id), count(*), min(a.n), max(a.n), min(a.d), max(a.d)
  FROM (
    SELECT key_id, note_id, 'h' AS kind, NULL::float8 AS n, NULL::bigint AS d
      FROM note_attrs WHERE vault_id = $1 AND h IS NOT NULL
    UNION ALL
    SELECT key_id, note_id, 'n', n, NULL FROM note_attrs WHERE vault_id = $1 AND n IS NOT NULL
    UNION ALL
    SELECT key_id, note_id, 'd', NULL, d FROM note_attrs WHERE vault_id = $1 AND d IS NOT NULL
  ) a
  WHERE NOT EXISTS (
    SELECT 1 FROM notes t
    WHERE t.id = a.note_id AND t.vault_id = $1 AND t.deleted_at IS NOT NULL
  )
  GROUP BY a.key_id
  """

  # The most used exact values per key, with one sample note each to read the
  # value's text from. The sample is the lowest note id, and ties on count
  # break on it, so samples overlap across keys and values: one-note values
  # (urls, ids) of every key land on the same lowest-id notes, ~50 decrypts
  # instead of 50 per key. uuid has no min().
  @values_sql """
  SELECT key_id, h, notes, sample FROM (
    SELECT a.key_id, a.h, count(DISTINCT a.note_id) AS notes, min(a.note_id::text)::uuid AS sample,
           row_number() OVER (
             PARTITION BY a.key_id
             ORDER BY count(DISTINCT a.note_id) DESC, min(a.note_id::text), a.h
           ) AS rn
    FROM note_attrs a
    WHERE a.vault_id = $1 AND a.h IS NOT NULL
      AND NOT EXISTS (
        SELECT 1 FROM notes t
        WHERE t.id = a.note_id AND t.vault_id = $1 AND t.deleted_at IS NOT NULL
      )
    GROUP BY a.key_id, a.h
  ) v
  WHERE rn <= #{@top_values}
  """

  # The same counts over chosen notes (`$2`), found by primary key. The vault
  # is checked, not offered as a key: a vault the statistics have not seen (a
  # first sync) is costed at one row, and its whole index would be read.
  @of_notes_stats_sql String.replace(
                        @stats_sql,
                        "WHERE vault_id = $1 AND",
                        "WHERE (vault_id = $1) IS TRUE AND note_id = ANY($2) AND"
                      )
  @of_notes_values_sql String.replace(
                         @values_sql,
                         "WHERE a.vault_id = $1 AND",
                         "WHERE (a.vault_id = $1) IS TRUE AND a.note_id = ANY($2) AND"
                       )

  @named_names Map.new(FrontmatterKeys.named(), fn {name, id} -> {id, Atom.to_string(name)} end)

  @doc "The fields of `vault`, most used first. `{:ok, []}` for a user without a DEK."
  @spec list(map(), map()) :: {:ok, [field()]}
  def list(user, vault) do
    with dek when is_binary(dek) <- Crypto.dek_or_nil!(user),
         seq when is_integer(seq) <- current_seq(user, vault) do
      fk = Crypto.dek_filter_key_from_bytes(dek)
      {:ok, cached(user, vault, seq, fn -> build(user, vault, fk, dek, :all, @top_values) end)}
    else
      _no_dek_or_vault -> {:ok, []}
    end
  end

  @doc """
  The fields that the notes `ids` of `vault` use, most used first, with the
  `values` most used values of each. For a bounded set of notes (a folder's
  newest): one read by primary key, not cached.
  """
  @spec of_notes(map(), map(), [Ecto.UUID.t()], non_neg_integer()) :: {:ok, [field()]}
  def of_notes(_user, _vault, [], _values), do: {:ok, []}

  def of_notes(user, vault, ids, values) do
    with {:ok, fk} <- Crypto.dek_filter_key(user),
         {:ok, dek} <- Crypto.get_dek(user) do
      {_complete?, fields} = build(user, vault, fk, dek, ids, values)

      {:ok, fields}
    else
      _no_dek -> {:ok, []}
    end
  end

  defp cached(user, vault, seq, build) do
    key = {vault.id, user.id}

    case Cache.get(:field_catalog, key) do
      {:ok, {^seq, catalog}} ->
        catalog

      other ->
        # A previous seq's entry: drop it first, so the fetch below loads.
        if other != :miss, do: Cache.evict_local(:field_catalog, vault.id)

        case Cache.fetch(:field_catalog, key, fn -> stamp(seq, build.()) end) do
          {_seq, catalog} -> catalog
        end
    end
  end

  # A partial catalog (a decrypt failed) is returned but not stored, so the
  # next call retries instead of serving the gap until the next write.
  defp stamp(seq, {:ok, catalog}), do: {seq, catalog}
  defp stamp(seq, {:partial, catalog}), do: Cache.no_store({seq, catalog})

  @doc "Drop every cached catalog of `vault_id` (after an index pass commits), cluster-wide."
  @spec evict(Ecto.UUID.t()) :: :ok
  def evict(vault_id), do: Cache.evict(:field_catalog, vault_id)

  @doc false
  # The catalog's SQL and params, for the query-plan tests.
  @spec explain_queries(Ecto.UUID.t()) :: [{String.t(), list()}]
  def explain_queries(vault_id) do
    params = [Ecto.UUID.dump!(vault_id)]
    [{@stats_sql, params}, {@values_sql, params}]
  end

  # nil when the vault is not this user's (RLS hides its row).
  defp current_seq(user, vault) do
    query = from(v in Vault, where: v.id == ^vault.id, select: v.change_seq)
    Repo.with_tenant!(user.id, fn -> Repo.one(query) end)
  end

  defp count(vault, :all) do
    params = [Ecto.UUID.dump!(vault.id)]
    {Repo.query!(@stats_sql, params).rows, Repo.query!(@values_sql, params).rows}
  end

  defp count(vault, ids) do
    params = [Ecto.UUID.dump!(vault.id), Enum.map(ids, &Ecto.UUID.dump!/1)]

    {Repo.query!(@of_notes_stats_sql, params).rows,
     Repo.query!(@of_notes_values_sql, params).rows}
  end

  defp build(user, vault, fk, dek, notes, top) do
    {stats, values, keys} =
      Repo.with_tenant!(user.id, fn ->
        {stats, values} = count(vault, notes)
        # Each key's rows come most used first (`rn`).
        values = top_of_each(values, top)
        user_ids = for [id | _] <- stats, id >= FrontmatterKeys.first_user_id(), do: id

        keys =
          Repo.all(
            from(k in FrontmatterKey, where: k.user_id == ^user.id and k.key_id in ^user_ids)
          )

        {stats, values, keys}
      end)

    {names_ok?, user_names} = user_key_names(keys, dek, user)
    names = Map.merge(@named_names, user_names)
    {texts_ok?, texts} = value_texts(user, vault, values, fk)

    values_by_key =
      values
      |> Enum.group_by(&hd/1)
      |> Map.new(fn {key_id, rows} ->
        {key_id,
         for([_k, h, count, _s] <- rows, text = texts[h], do: %{value: text, count: count})
         |> Enum.sort_by(&{-&1.count, &1.value})}
      end)

    fields =
      stats
      |> Enum.flat_map(fn [key_id | _] = row ->
        case names do
          %{^key_id => name} -> [field(name, row, Map.get(values_by_key, key_id, []))]
          _ -> []
        end
      end)
      |> Enum.sort_by(&{-&1.note_count, &1.name})

    {if(names_ok? and texts_ok?, do: :ok, else: :partial), fields}
  end

  defp top_of_each(rows, @top_values), do: rows

  defp top_of_each(rows, top),
    do:
      rows
      |> Enum.group_by(&hd/1)
      |> Enum.flat_map(fn {_key, rows} ->
        rows |> Enum.sort_by(fn [_k, _h, count, _s] -> -count end) |> Enum.take(top)
      end)

  defp field(name, [_id, h?, n?, d?, notes, rows, n_min, n_max, d_min, d_max], values) do
    %{
      name: name,
      kinds: kinds(h?, n?, d?, values),
      list: rows > notes,
      note_count: notes,
      number_range: if(n?, do: %{min: n_min, max: n_max}),
      date_range: if(d?, do: %{min: date(d_min), max: date(d_max)}),
      values: values
    }
  end

  defp kinds(h?, n?, d?, values) do
    exact = if boolean?(values), do: "boolean", else: "string"
    for {true, kind} <- [{h?, exact}, {n?, "number"}, {d?, "date"}], do: kind
  end

  defp boolean?([]), do: false
  defp boolean?(values), do: Enum.all?(values, &(String.downcase(&1.value) in ~w(true false)))

  # A date-only value is stored as that day's midnight UTC.
  defp date(unix) when rem(unix, @day) == 0,
    do: unix |> DateTime.from_unix!() |> DateTime.to_date() |> Date.to_iso8601()

  defp date(unix), do: unix |> DateTime.from_unix!() |> DateTime.to_iso8601()

  defp user_key_names(keys, dek, user) do
    for key <- keys, reduce: {true, %{}} do
      {ok?, acc} ->
        case FrontmatterKeys.name(key, dek) do
          {:ok, name} ->
            {ok?, Map.put(acc, key.key_id, name)}

          :error ->
            DecryptFailure.log("field_catalog_key_decrypt_failed", :decrypt_failed,
              user_id: user.id
            )

            {false, acc}
        end
    end
  end

  # value HMAC => text, from each sample note's frontmatter (and, for `type`
  # and `tags`, the note row's own blind-index inputs).
  # ponytail: one decrypt per distinct sample note. Samples are the lowest
  # note id per value and ties break on it, so they overlap; keys whose
  # one-note values sit on disjoint notes still pay up to 50 x keys decrypts
  # on a cache miss (the CRDT state is never loaded). Cap the samples if a
  # cold catalog shows up in traces.
  @doc false
  # Rows as `@values_sql` gives them: the hash second, the sample note last.
  def value_texts(_user, _vault, [], _fk), do: {true, %{}}

  def value_texts(user, vault, values, fk) do
    values
    |> Enum.map(&List.last/1)
    |> Enum.uniq()
    |> Enum.map(&Ecto.UUID.load!/1)
    |> Enum.chunk_every(@samples_at_once)
    |> Enum.reduce({true, %{}}, &sample_texts(user, vault, &1, fk, &2))
  end

  # A sample is a whole note, so few are held at once and only texts are kept.
  defp sample_texts(user, vault, ids, fk, found) do
    # Each sample by primary key, never a walk of the vault.
    query =
      Notes.scoped_live(user, vault)
      |> NoteBody.select_note(NoteBody.read_fields())
      |> IdWindows.by_id(ids)

    notes = Repo.with_tenant!(user.id, fn -> Repo.all(query) end)

    notes
    |> Crypto.decrypt_notes_batch(user)
    |> Enum.zip(notes)
    |> Enum.reduce(found, fn
      {{:ok, note}, _row}, {ok?, acc} ->
        {ok?, Map.merge(acc, note_texts(note, fk))}

      {{:error, reason}, row}, {_ok?, acc} ->
        DecryptFailure.log("field_catalog_decrypt_failed", reason,
          user_id: user.id,
          note_id: row.id
        )

        {false, acc}
    end)
  end

  defp note_texts(note, fk) do
    frontmatter =
      case note.content && Frontmatter.split(note.content) do
        {block, _body} when is_binary(block) ->
          for s <- leaves(OkfFields.values(Frontmatter.parse(block))),
              into: %{},
              do: {FilterId.value_hmac(fk, s), s}

        _ ->
          %{}
      end

    tags = Map.new(note.tags || [], &{Crypto.hmac_field(fk, &1), &1})

    type =
      if note.type,
        do: %{Crypto.hmac_field(fk, OkfFields.normalize_type(note.type)) => note.type},
        else: %{}

    frontmatter |> Map.merge(tags) |> Map.merge(type)
  end

  # Every string-like leaf, nested aliases (`generated.by`, `verified[].by`)
  # included: the HMAC lookup picks the ones that are values.
  defp leaves(map) when is_map(map), do: map |> Map.values() |> Enum.flat_map(&leaves/1)
  defp leaves(list) when is_list(list), do: Enum.flat_map(list, &leaves/1)
  defp leaves(s) when is_binary(s) and s != "", do: [s]
  defp leaves(b) when is_boolean(b), do: [to_string(b)]
  defp leaves(n) when is_number(n), do: [to_string(n)]
  defp leaves(_other), do: []
end
