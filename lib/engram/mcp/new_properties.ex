defmodule Engram.MCP.NewProperties do
  @moduledoc """
  Tells the caller of a save which of the note's properties and values the
  vault has never used, and what it uses instead (`status: approved-design` is
  new here; in use: approved, draft). AI otherwise adds a new spelling each
  time and nobody notices. It states facts and refuses nothing.

  Silent about free text: a property counts as a fixed set of values only when
  at least half its uses are values more than one note has, each value counted
  up to 50 notes. In two real vaults that parted `status` or `clinic` (0.50 and
  up) from `duration` or `visit` (0.00).

  Index probes only, so a save costs the same in any vault: one per name and
  value, and for a new value at most 64 distinct values of its property.
  Compares with the search index, which the save has not reached yet, so what
  the note itself had before is not new.
  """

  import Ecto.Query, only: [dynamic: 2]

  alias Engram.Crypto
  alias Engram.Folders.Rows
  alias Engram.Notes
  alias Engram.Notes.FieldCatalog
  alias Engram.Notes.FlatFields
  alias Engram.Notes.Frontmatter
  alias Engram.Notes.FrontmatterKeys
  alias Engram.Notes.Helpers
  alias Engram.Notes.OkfFields
  alias Engram.Repo
  alias Engram.Text
  alias Engram.Vector.FilterId

  # Named in one reply.
  @names 5
  @properties 3
  @in_use 8
  # The notes of the folder asked which properties they have.
  @neighbours 20
  # A longer value is a sentence, not a choice.
  @value_chars 60
  @distinct 64
  # Bounds what a save costs. A value weighs at most this many notes in
  # `fixed_set?/1`, so many one-off values outweigh a popular one.
  @count_to 50
  # New values looked up for one save.
  @asked 500

  # `(SELECT ... LIMIT 1) IS NOT NULL`, not EXISTS: the planner may answer an
  # EXISTS by hashing every row of the vault.
  @known_keys_sql """
  SELECT t.k FROM unnest($2::int2[]) AS t(k)
  WHERE (SELECT 1 FROM note_attrs a
         WHERE a.vault_id = $1 AND a.key_id = t.k AND a.h IS NOT NULL LIMIT 1) IS NOT NULL
     OR (SELECT 1 FROM note_attrs a
         WHERE a.vault_id = $1 AND a.key_id = t.k AND a.n IS NOT NULL LIMIT 1) IS NOT NULL
     OR (SELECT 1 FROM note_attrs a
         WHERE a.vault_id = $1 AND a.key_id = t.k AND a.d IS NOT NULL LIMIT 1) IS NOT NULL
  """

  @known_values_sql """
  SELECT t.k, t.h FROM unnest($2::int2[], $3::bytea[]) AS t(k, h)
  WHERE (SELECT 1 FROM note_attrs a
         WHERE a.vault_id = $1 AND a.key_id = t.k AND a.h = t.h LIMIT 1) IS NOT NULL
  """

  # Each property's distinct values, one index probe per value, with how many
  # notes have it, counted to `@count_to`. Trashed notes count too: looking each
  # note up was most of the cost, and this only weighs values.
  @values_sql """
  WITH RECURSIVE v(k, h, i) AS (
    SELECT t.k, (SELECT a.h FROM note_attrs a
                 WHERE a.vault_id = $1 AND a.key_id = t.k AND a.h IS NOT NULL
                 ORDER BY a.h LIMIT 1), 1
    FROM unnest($2::int2[]) AS t(k)
    UNION ALL
    SELECT v.k, (SELECT a.h FROM note_attrs a
                 WHERE a.vault_id = $1 AND a.key_id = v.k AND a.h > v.h
                 ORDER BY a.h LIMIT 1), v.i + 1
    FROM v WHERE v.h IS NOT NULL AND v.i < #{@distinct}
  )
  SELECT v.k, v.h, (
    SELECT count(*) FROM (
      SELECT 1 FROM note_attrs a
      WHERE a.vault_id = $1 AND a.key_id = v.k AND a.h = v.h
      LIMIT #{@count_to}
    ) s
  ) FROM v
  WHERE v.h IS NOT NULL
  """

  # A live note for each value about to be named, among its first `@count_to`:
  # a value only trashed notes have is not in use. One whose first `@count_to`
  # are all trashed is left out too: it is advice, and the bound keeps it cheap.
  @samples_sql """
  SELECT t.k, t.h, l.note_id FROM unnest($2::int2[], $3::bytea[]) AS t(k, h)
  CROSS JOIN LATERAL (
    SELECT s.note_id FROM (
      SELECT a.note_id FROM note_attrs a
      WHERE a.vault_id = $1 AND a.key_id = t.k AND a.h = t.h
      LIMIT #{@count_to}
    ) s
    WHERE (SELECT n.deleted_at IS NULL FROM notes n WHERE n.id = s.note_id)
    LIMIT 1
  ) l
  """

  @doc """
  The note about what `content`, saved at `path`, brings that `vault` does not
  have, or nil. Runs inside the caller's tenant transaction.
  """
  @spec text(map(), map(), String.t(), String.t()) :: String.t() | nil
  def text(user, vault, path, content) do
    with {block, _body} when is_binary(block) <- Frontmatter.split(content),
         values when values != %{} <- OkfFields.values(Frontmatter.parse(block)),
         {:ok, fk} <- Crypto.dek_filter_key(user) do
      {_title, tags} = Helpers.extract_title_and_tags(content, path)
      ctx = %{user: user, vault: vault, id: Ecto.UUID.dump!(vault.id), fk: fk}
      say(ctx, Helpers.extract_folder(path), saved(ctx, values, tags))
    else
      _ -> nil
    end
  end

  defp say(ctx, folder, saved) do
    known = known_keys(ctx, Map.keys(saved.ids))
    new_ids = for {id, name} <- saved.ids, id not in known, do: name
    new = Enum.sort(Enum.uniq(saved.unknown ++ new_ids))
    lines = names(ctx, folder, new) ++ values(ctx, saved, known)

    if lines != [],
      do:
        Enum.join(
          [
            "New in this vault. If it means the same as one in use, change it to that one:"
            | lines
          ],
          "\n"
        )
  end

  # What the index pass will write for the note, from the same code.
  defp saved(ctx, values, tags) do
    flat = FlatFields.from_values(values, ctx.fk)
    ids = FrontmatterKeys.lookup(ctx.user.id, Map.keys(flat.names))
    type = if is_binary(values["type"]), do: values["type"]

    rows =
      flat
      |> FlatFields.put_key_ids(ids)
      |> FlatFields.attr_rows(%{
        id: nil,
        user_id: nil,
        vault_id: nil,
        type_hmac: type && hash(ctx, FrontmatterKeys.named_id(:type), type),
        tags_hmac: Enum.map(tags, &hash(ctx, FrontmatterKeys.named_id(:tags), &1))
      })

    named = Map.new(FrontmatterKeys.named(), fn {name, id} -> {id, Atom.to_string(name)} end)
    own = own_names(ctx, values, ids)

    %{
      ids: rows |> Enum.map(& &1.key_id) |> Enum.uniq() |> Map.new(&{&1, own[&1] || named[&1]}),
      unknown: for({hmac, name} <- flat.names, not is_map_key(ids, hmac), do: name),
      rows: for(%{h: h, key_id: id} when is_binary(h) <- rows, do: {id, h}) |> Enum.uniq(),
      texts: Enum.uniq(tags ++ strings(values))
    }
  end

  # `%{property id => the name the note writes}`: `date` is stored as `created`.
  defp own_names(ctx, values, ids) do
    named = Map.new(FrontmatterKeys.named(), fn {name, id} -> {Atom.to_string(name), id} end)

    for {key, value} <- values,
        flat = FlatFields.from_values(%{key => value}, ctx.fk),
        %{key_id: id} <-
          flat
          |> FlatFields.put_key_ids(ids)
          |> FlatFields.attr_rows(%{id: nil, user_id: nil, vault_id: nil}),
        reduce: %{} do
      # `source` over `resource`, where a note has both: its value is the one kept.
      acc ->
        if id == named[String.downcase(key)],
          do: Map.put(acc, id, key),
          else: Map.put_new(acc, id, key)
    end
  end

  defp strings(values) do
    for value <- Map.values(values), text <- List.wrap(value), is_binary(text), do: text
  end

  # A value's hash as `note_attrs` has it: `type` and `tags` come from the
  # note row's own blind indexes.
  defp hash(ctx, id, text) do
    cond do
      id == FrontmatterKeys.named_id(:tags) ->
        Crypto.hmac_field(ctx.fk, text)

      id == FrontmatterKeys.named_id(:type) ->
        Crypto.hmac_field(ctx.fk, OkfFields.normalize_type(text))

      true ->
        FilterId.value_hmac(ctx.fk, text)
    end
  end

  # ---- names ---------------------------------------------------------------

  defp names(_ctx, _folder, []), do: []

  defp names(ctx, folder, new) do
    beside = beside(ctx, folder)
    new = Enum.take(new, @names)
    alike = alike_names(ctx, new)

    lines =
      for name <- new, alike[name] || beside != [] do
        "- property `#{shown(name)}`" <> like(alike[name])
      end

    if lines != [] and beside != [],
      do: lines ++ ["  Properties in this folder: #{Enum.map_join(beside, ", ", &shown/1)}"],
      else: lines
  end

  defp like(nil), do: ""
  defp like(text), do: ", like `#{shown(text)}` in use"

  # `%{name => another spelling of it that the vault uses}`.
  defp alike_names(ctx, names) do
    pairs =
      for name <- names,
          other <- spellings(name),
          do: {name, other, FilterId.key_hmac(ctx.fk, other)}

    ids = FrontmatterKeys.lookup(ctx.user.id, Enum.map(pairs, &elem(&1, 2)))
    named = Map.new(FrontmatterKeys.named(), fn {name, id} -> {Atom.to_string(name), id} end)

    found =
      for {name, other, hmac} <- pairs, id = named[other] || ids[hmac], do: {name, other, id}

    known = known_keys(ctx, found |> Enum.map(&elem(&1, 2)) |> Enum.uniq())

    for {name, other, id} <- found,
        id in known,
        reduce: %{},
        do: (acc -> Map.put_new(acc, name, other))
  end

  # The properties the folder's newest notes have.
  defp beside(ctx, folder) do
    id =
      if folder == "",
        do: Rows.root_id(ctx.vault.id),
        else: Rows.ids_by_path(ctx.user, ctx.vault.id, [folder])[folder]

    if id do
      {:ok, notes} =
        Notes.list_recent_notes(ctx.user, ctx.vault, @neighbours,
          where: dynamic([n], n.folder_ref_id == ^id)
        )

      {:ok, fields} = FieldCatalog.of_notes(ctx.user, ctx.vault, Enum.map(notes, & &1.id), 0)
      fields |> Enum.take(@in_use) |> Enum.map(& &1.name)
    else
      []
    end
  end

  # ---- values --------------------------------------------------------------

  defp values(ctx, saved, known) do
    by_id =
      ctx
      |> new_values(
        saved.rows
        |> Enum.filter(fn {id, _h} -> id in known end)
        |> Enum.take(@asked)
      )
      |> name_values(ctx, saved.texts)
      |> Enum.filter(fn {_id, text} -> text && String.length(text) <= @value_chars end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.sort()
      |> Enum.take(@properties)
      |> Enum.map(fn {id, texts} -> {id, Enum.take(texts, @names)} end)

    if by_id == [] do
      []
    else
      in_use = in_use(ctx, Enum.map(by_id, &elem(&1, 0)))
      alike = alike_values(ctx, by_id)

      for {id, texts} <- by_id, text <- texts, alike[{id, text}] || in_use[id] do
        "- `#{shown(saved.ids[id])}: #{shown(text)}`" <>
          like(alike[{id, text}]) <> if(in_use[id], do: ". In use: #{in_use[id]}", else: "")
      end
    end
  end

  defp new_values(_ctx, []), do: []
  defp new_values(ctx, rows), do: rows -- known_values(ctx, rows)

  # Each text is hashed once per way of hashing, never once per value.
  defp name_values(rows, ctx, texts) do
    by_hash =
      for id <- rows |> Enum.map(&elem(&1, 0)) |> Enum.uniq_by(&hash_kind/1),
          text <- texts,
          into: %{},
          do: {hash(ctx, id, text), text}

    for {id, h} <- rows, do: {id, by_hash[h]}
  end

  defp hash_kind(id) do
    if id in [FrontmatterKeys.named_id(:tags), FrontmatterKeys.named_id(:type)],
      do: id,
      else: :value
  end

  # `%{{property id, value} => another spelling of it that the vault uses}`.
  defp alike_values(ctx, by_id) do
    tried =
      for {id, texts} <- by_id,
          text <- texts,
          other <- spellings(text),
          do: {{id, text}, other, {id, hash(ctx, id, other)}}

    known = ctx |> known_values(Enum.map(tried, &elem(&1, 2))) |> MapSet.new()

    for {value, other, row} <- tried,
        MapSet.member?(known, row),
        reduce: %{},
        do: (acc -> Map.put_new(acc, value, other))
  end

  # `%{property id => its values, most used first}`, for those with a fixed set.
  defp in_use(ctx, ids) do
    kept =
      Repo.query!(@values_sql, [ctx.id, ids]).rows
      |> Enum.group_by(&hd/1)
      |> Enum.filter(fn {_id, rows} -> fixed_set?(for [_k, _h, notes] <- rows, do: notes) end)
      |> Enum.flat_map(fn {_id, rows} ->
        rows |> Enum.sort_by(fn [_k, _h, notes] -> -notes end) |> Enum.take(@in_use)
      end)

    live = live_samples(ctx, kept)
    {_complete?, texts} = FieldCatalog.value_texts(ctx.user, ctx.vault, live, ctx.fk)
    live = MapSet.new(live, fn [id, h, _note] -> {id, h} end)

    for([id, h, _notes] <- kept, {id, h} in live, text = texts[h], do: {id, shown(text)})
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {id, texts} -> {id, Enum.join(texts, ", ")} end)
  end

  defp live_samples(_ctx, []), do: []

  defp live_samples(ctx, rows) do
    {ids, hashes} = rows |> Enum.map(fn [id, h, _notes] -> {id, h} end) |> Enum.unzip()
    Repo.query!(@samples_sql, [ctx.id, ids, hashes]).rows
  end

  @doc false
  # At least half the uses are values that more than one note has.
  def fixed_set?(counts) do
    reused = counts |> Enum.filter(&(&1 > 1)) |> Enum.sum()
    reused > 0 and reused * 2 >= Enum.sum(counts)
  end

  # ---- shared --------------------------------------------------------------

  defp known_keys(_ctx, []), do: []

  defp known_keys(ctx, ids),
    do: Repo.query!(@known_keys_sql, [ctx.id, ids]).rows |> List.flatten()

  defp known_values(_ctx, []), do: []

  defp known_values(ctx, rows) do
    {ids, hashes} = Enum.unzip(rows)
    for [id, h] <- Repo.query!(@known_values_sql, [ctx.id, ids, hashes]).rows, do: {id, h}
  end

  @doc false
  # Other ways to write the same word: singular or plural, and the words
  # joined by a dash, an underscore, a space or nothing. Case never counts.
  def spellings(text) do
    text = String.downcase(text)
    words = String.split(text, ~r/[-_ ]+/u, trim: true)
    joined = for by <- ["-", "_", " ", ""], do: Enum.join(words, by)

    joined
    |> Enum.flat_map(&[&1 | numbers(&1)])
    |> Enum.uniq()
    |> List.delete(text)
  end

  defp numbers(word) do
    cond do
      String.length(word) < 3 ->
        []

      String.ends_with?(word, "ies") ->
        [String.replace_suffix(word, "ies", "y")]

      String.ends_with?(word, "es") ->
        [String.slice(word, 0..-2//1), String.slice(word, 0..-3//1)]

      String.ends_with?(word, "s") ->
        [String.slice(word, 0..-2//1), word <> "es"]

      String.ends_with?(word, "y") ->
        [word <> "s", String.replace_suffix(word, "y", "ies")]

      true ->
        [word <> "s", word <> "es"]
    end
  end

  defp shown(text),
    do: text |> String.replace(~r/[\s`]+/u, " ") |> Text.truncate(@value_chars)
end
