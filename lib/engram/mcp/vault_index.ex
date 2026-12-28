defmodule Engram.MCP.VaultIndex do
  @moduledoc """
  A folder's index: an ordinary note, `_index.md` or what the vault calls it
  (`Engram.Vaults.IndexName`), that says, in the user's own words, what belongs
  in that folder and those below it, and how notes
  there are written. The closest one wins. Engram checks nothing in it.

  AI rarely opens one unasked, so the replies where it matters carry it:
  `list_vaults` the first paragraph of each vault's top index, `list_folder`
  every index that applies, a save the closest one. `setup_index` says how to
  write one.

  Added after the call's transaction has ended (`EngramWeb.McpController`), to
  a reply that is already complete, so no failure here can undo a save or cost
  the caller its reply. In the text and in `structuredContent`: some clients
  show the model only one of them.

  Behind the `mcp_vault_index` flag, default off.
  """

  import Ecto.Query, only: [dynamic: 1, from: 2]

  alias Engram.Crypto
  alias Engram.Folders.Rows

  alias Engram.MCP.KeepReply
  alias Engram.MCP.NewProperties
  alias Engram.Notes
  alias Engram.Notes.Frontmatter
  alias Engram.Notes.Helpers
  alias Engram.Notes.Name
  alias Engram.Notes.PathSanitizer
  alias Engram.Repo
  alias Engram.Text
  alias Engram.Vaults
  alias Engram.Vaults.IndexName
  alias Engram.Vaults.WelcomeNote

  @saves ~w(create_note write_note append_to_note)
  @moves ~w(move_item rename_note)
  @tools ~w(list_vaults list_folder setup_index update_frontmatter) ++ @saves ++ @moves
  # Shared by the vaults of one list: ten can each say 600 characters. Measured
  # 2026-12-26 (24 notes, 5 vaults): one line places the plain ones, the
  # awkward ones need the sentences that say what goes where, and a cut at 300
  # lost some of those. So a few vaults show all they wrote.
  @purpose_chars 6_000
  # Every save pays for its index, so a save gets the closest one, shorter.
  @save_bytes 2_000
  @index_bytes 4_000
  @reply_bytes 8_000
  # Less room than this shows a fragment, so the index is left out.
  @least_bytes 200
  # Notes read past this much stored text are not read; the closest index is
  # read whatever its size. One read per call, one per vault for `list_vaults`.
  @read_bytes 256_000
  @levels 12
  @vaults 20
  # A folder row this young was made by the call that just ended.
  @new_folder_s 10
  @folders 40
  # Note titles read to tell the language of a vault without an index.
  @titles 50
  # Asked of a save that made its note.
  @fits "This folder's index is below. Check the note fits it."

  @spec enabled?() :: boolean()
  def enabled?, do: Engram.ServiceConfig.get(:mcp_vault_index, false) == true

  @doc "The folders of `vault` that have an index of their own (\"\" = the vault), at most 500."
  @spec folders(map(), map()) :: [String.t()]
  def folders(user, vault) do
    with {:ok, fk} <- Crypto.dek_filter_key(user),
         {:ok, dek} <- Crypto.get_dek(user) do
      # Every capitalization of the name shares one key, and `name_key` is that
      # key then the folder's id: one range of `notes_name_key_live`. A name
      # with accents has two forms, so two ranges.
      in_range =
        vault
        |> names()
        |> Enum.map(&Name.ci_hmac(fk, &1))
        |> Enum.uniq()
        |> Enum.reduce(dynamic(false), fn key, any ->
          {from, to} = {key <> <<0::128>>, key <> :binary.copy(<<255>>, 16)}
          dynamic(^any or fragment("name_key BETWEEN ? AND ?", ^from, ^to))
        end)

      root = Rows.root_id(vault.id)

      Repo.with_tenant!(user.id, fn ->
        ids =
          Repo.all(
            from(n in Notes.scoped_live(user, vault),
              where: ^in_range,
              select: n.folder_ref_id,
              limit: 500
            )
          )

        paths = Rows.paths_by_ids(dek, vault.id, Enum.reject(ids, &(&1 in [nil, root])))
        top = if Enum.any?(ids, &(&1 in [nil, root])), do: [""], else: []
        top ++ (paths |> Map.values() |> Enum.reject(&is_nil/1))
      end)
    else
      _no_dek -> []
    end
  end

  @doc "Adds the index to the `reply` of `tool`, or returns it unchanged."
  @spec add(term(), String.t(), map(), term(), map()) :: term()
  def add({:ok, text, structured} = reply, tool, user, scope, args) when is_map(structured) do
    if tool in @tools and enabled?() do
      with_index =
        guarded(tool, user, reply, fn -> put(tool, text, structured, user, scope, args) end)

      # Apart, so its failure cannot take the index along.
      case new_content(tool, structured, args) do
        nil ->
          with_index

        content ->
          guarded(tool, user, with_index, fn -> put_new(with_index, user, scope, content) end)
      end
    else
      reply
    end
  end

  def add(reply, _tool, _user, _scope, _args), do: reply

  # One transaction for every read in `fun`: each would open its own.
  defp guarded(tool, user, reply, fun) do
    KeepReply.run(reply, tool, "mcp vault index failed", fn ->
      Repo.with_tenant!(user.id, fun)
    end)
  end

  defp put("list_vaults", text, %{"vaults" => rows} = structured, user, vaults, _args) do
    purposes =
      for vault <- Enum.take(vaults, @vaults),
          [%{text: index} | _] <- [indexes(user, vault, "")],
          purpose = purpose(index),
          into: %{},
          do: {to_string(vault.id), purpose}

    if purposes != %{} do
      share = share(Enum.map(purposes, fn {_id, purpose} -> String.length(purpose) end))
      purposes = Map.new(purposes, fn {id, purpose} -> {id, shorten(purpose, share)} end)

      rows =
        Enum.map(rows, fn row ->
          case Map.fetch(purposes, row["id"]) do
            {:ok, purpose} -> Map.put(row, "purpose", purpose)
            :error -> row
          end
        end)

      lines = for %{"purpose" => purpose} = row <- rows, do: "- **#{row["name"]}**: #{purpose}"
      text = Enum.join([text, "", "What each vault is for:" | lines], "\n")
      {:ok, text, %{structured | "vaults" => rows}}
    end
  end

  defp put("list_folder", _text, _structured, _user, _vault, %{"cursor" => cursor})
       when cursor not in [nil, ""],
       do: nil

  # Asked to set one up: say what an index is where one is missing, then the
  # steps, last because that is what the model does next.
  defp put("setup_index", text, %{"folder" => folder} = structured, user, vault, _args) do
    found = indexes(user, vault, folder)

    {next, missing} =
      if own?(found, folder) do
        {change_steps(hd(found).path), nil}
      else
        name = name_for(user, vault)
        # As the vault will be once it has the name.
        named = %{vault | index_name: name}

        there = if IndexName.of(vault) != name, do: indexes(user, named, folder), else: []

        if own?(there, folder) do
          unnamed(hd(there).path, name)
        else
          {blank, near} = blank_and_near(user, named, folder)
          path = blank || Path.join(folder, name)

          {draft_steps(path, blank, near, new_name(vault, name, blank)),
           missing(folder, found, path)}
        end
      end

    next =
      "These steps are for the index. If the user asked to sort or move notes, use the facts " <>
        "above and skip them.\n" <> next

    index =
      [missing, render(found, @index_bytes, @reply_bytes)]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join("\n\n")

    {:ok, Enum.join([index, text, next], "\n\n"),
     Map.merge(structured, %{"index" => index, "next" => next})}
  end

  defp put("list_folder", text, structured, user, vault, args) do
    folder = args["folder"] || ""

    case indexes(user, vault, folder) do
      [] ->
        nil

      found ->
        index = render(found, @index_bytes, @reply_bytes)
        {:ok, index <> "\n\n" <> text, Map.put(structured, "index", index)}
    end
  end

  defp put(tool, text, %{"path" => path} = structured, user, vault, args)
       when tool in @saves do
    folder = Helpers.extract_folder(path)

    with ask when is_binary(ask) <- ask(tool, structured, args),
         nil <- if(ask == @fits, do: adopt(user, vault, path)),
         false <- Path.basename(path) in names(vault),
         found = indexes(user, vault, folder),
         index when is_binary(index) <-
           misnamed(ask, path, user, vault, folder, found) ||
             closest(ask, user, vault, folder, found) do
      {:ok, text <> "\n\n" <> index, Map.put(structured, "index", index)}
    else
      {:adopted, said} -> {:ok, text <> "\n\n" <> said, Map.put(structured, "index", said)}
      _ -> nil
    end
  end

  # `setup_index` asks for an old index.md to be renamed: that names the vault as
  # a first save does. A note that had the name before says nothing by moving.
  defp put(tool, text, structured, user, vault, _args) when tool in @moves do
    moved =
      for %{"ok" => true, "from" => from, "to" => to} <- List.wrap(structured["results"]),
          do: {from, to}

    renamed =
      for {from, to} <- [{structured["old_path"], structured["new_path"]} | moved],
          is_binary(from) and is_binary(to),
          IndexName.suggested(Path.basename(from)) != IndexName.suggested(Path.basename(to)),
          do: to

    case Enum.find_value(renamed, &adopt(user, vault, &1)) do
      {:adopted, said} -> {:ok, text <> "\n\n" <> said, structured}
      nil -> nil
    end
  end

  defp put(_tool, _text, _structured, _user, _scope, _args), do: nil

  # What the save brought that the vault does not have yet.
  defp put_new({:ok, text, %{"path" => path} = structured}, user, vault, content) do
    case NewProperties.text(user, vault, path, content) do
      nil -> {:ok, text, structured}
      new -> {:ok, text <> "\n\n" <> new, Map.put(structured, "new_properties", new)}
    end
  end

  defp new_content(tool, %{"path" => _}, %{"content" => content})
       when tool in ~w(create_note write_note) and is_binary(content),
       do: content

  # The properties the call set or added to, as a block of their own (JSON is
  # YAML): the note's others are not its doing.
  defp new_content("update_frontmatter", %{"path" => _, "frontmatter" => all}, args) do
    named =
      for ops <- [args["set"], args["add"]],
          is_map(ops),
          {key, _} <- ops,
          do: String.downcase(key)

    lines =
      for {key, value} <- all,
          String.downcase(key) in named,
          do: [Engram.Json.encode!(key), ": ", Engram.Json.encode!(value), "\n"]

    if lines != [], do: IO.iodata_to_binary(["---\n", lines, "---\n"])
  end

  defp new_content(_tool, _structured, _args), do: nil

  defp missing(folder, found, path) do
    what = if folder == "", do: "This vault", else: folder

    "#{what} has NO index of its own" <>
      if(found == [], do: ". ", else: "; the one below, from further up, applies. ") <>
      "Without one, AI guesses where notes go and how they are written, and guesses " <>
      "differently each time. An index is a note at #{path} that says, in the user's own " <>
      "way, what belongs here and how notes are named, tagged and formatted. It covers the " <>
      "folders below too."
  end

  # Without them ChatGPT saved a list of links, with no rules in it, and told
  # the user it was done.
  defp draft_steps(path, blank, near, new_name) do
    "NOTHING IS SAVED YET. Next:\n" <>
      convert(near, blank, path) <>
      "1. Read three to five of the notes, then draft #{path}: what belongs here and what does " <>
      "not, how notes are named, tagged and formatted, and links to at most 10 key notes. " <>
      "Write it in the language of the notes. " <>
      "Write no rule the notes do not show, and do not list every note. With no notes yet, ask " <>
      "the user what belongs here.\n" <>
      "2. Show the user the whole draft, ask what to change, and STOP. Being asked to set up " <>
      "an index is not a yes to the draft." <>
      new_name <>
      "\n" <>
      "3. When they agree, save it with write_note at #{path}" <>
      if(blank, do: ", with the base_hash of the empty note there", else: "") <>
      ". If you have no write_note, give the user the text to save."
  end

  defp change_steps(own) do
    "NOTHING IS CHANGED YET. Next:\n" <>
      "1. Compare the index with the facts above: what it misses, and what the notes do " <>
      "differently.\n" <>
      "2. Show the user each change you suggest, ask, and STOP.\n" <>
      "3. Make the ones they agree to with edit_note on #{own}. If you have no edit_note, give " <>
      "the user the new text."
  end

  # An `index.md` can be a web page or an old list of links, so it is never taken
  # for the index: the user says whether it is.
  defp convert(nil, _blank, _right), do: ""

  defp convert(near, blank, right) do
    "0. #{near} is there, and Engram does not use it as the index. Ask the user whether it " <>
      "should be. If no, leave it as it is. If yes, #{make_index(near, blank, right)} Then call " <>
      "setup_index again and skip the rest.\n"
  end

  # How the note at `from` becomes the index. A blank one is no index yet, but
  # holds the path: a move onto it fails, and one beside it makes two.
  defp make_index(from, nil, right),
    do: "rename it now with move_item, from #{from} to #{right}."

  defp make_index(_from, blank, _right),
    do:
      "put its text in #{blank} now: that note is there but empty, so write_note needs its " <>
        "base_hash."

  # Asked only where the folder has no index: a note at an index path is blank.
  defp blank_index(user, vault, folder),
    do: user |> there(vault, folder, names(vault)) |> List.first()

  # The default too, where the vault has another name: an index from before.
  defp blank_and_near(user, vault, folder) do
    own = names(vault)
    near = (IndexName.spellings(IndexName.default()) ++ IndexName.spellings("index.md")) -- own
    found = there(user, vault, folder, own ++ near)
    {blank, others} = Enum.split_with(found, &(Path.basename(&1) in own))
    {List.first(blank), List.first(others)}
  end

  # The paths of `folder` that hold a note under one of `names`, in that order,
  # in one read however many names. `fetch` is nil where there is none.
  defp there(user, vault, folder, names) do
    paths = Enum.map(names, &Path.join(folder, &1))

    for {path, fetch} <- Notes.get_notes_within(user, vault, paths, @read_bytes),
        fetch.() != nil,
        do: path
  end

  # ChatGPT saved the index it was asked for as `Index.md`, twice, with the right
  # name in the tool text: no other AI would have been shown it. Said once, on
  # the save that made the note, and never where the folder has a real index.
  defp misnamed(@fits, path, user, vault, folder, found) do
    file = Path.basename(path)

    if IndexName.like?(file) and not own?(found, folder),
      do: told(file, path, user, vault, folder, name_for(user, vault))
  end

  defp misnamed(_ask, _path, _user, _vault, _folder, _found), do: nil

  # A word for an index without its underscore can be an ordinary title, so that
  # counts in the vault's own language only.
  defp told(file, path, user, vault, folder, name) do
    if file not in IndexName.spellings(name) and
         (String.starts_with?(file, "_") or
            IndexName.bare(file) in ["index.md", IndexName.bare(name)]) do
      blank = blank_index(user, %{vault | index_name: name}, folder)
      fix = make_index(path, blank, Path.join(folder, name))

      beside(user, vault, folder) <>
        "If this note is the folder's index, it is NOT DONE: Engram shows an index to AI " <>
        "only when it is named #{name}. Unless the user asked for this name, " <> fix
    end
  end

  defp names(vault), do: vault |> IndexName.of() |> IndexName.spellings()

  # The name a new index gets: the vault's, or while nobody chose one and no
  # index is there yet, the word for it in the language of the notes.
  defp name_for(user, vault) do
    if chosen?(user, vault) do
      IndexName.of(vault)
    else
      {:ok, notes} = Notes.list_recent_notes(user, vault, @titles)

      # Not the index itself, or saving it could change the answer, and not the
      # note Engram put in the vault.
      titles =
        for %{title: title, path: path} when is_binary(title) and is_binary(path) <- notes,
            path != WelcomeNote.path(),
            not IndexName.like?(Path.basename(path)),
            do: title

      IndexName.suggest(titles, user)
    end
  end

  # A stored name that cannot be read is still one somebody chose.
  defp chosen?(_user, %{index_name_ciphertext: ct}) when is_binary(ct), do: true
  defp chosen?(user, vault), do: folders(user, vault) != []

  defp new_name(vault, name, blank) do
    cond do
      IndexName.of(vault) == name ->
        ""

      # Filling a note that is there does not name the vault (`adopt/3`).
      blank ->
        " Ask them to set the index note name to #{name} in the vault settings of the Engram " <>
          "web app too: until then Engram shows this index to no AI."

      true ->
        " Tell them its name too: every index of this vault will be named #{name}, which they " <>
          "can change in the vault settings of the Engram web app."
    end
  end

  # A note is there under the name the vault would get, made in Obsidian or by
  # hand. Whether it is an index is the user's to say, and its text stays.
  defp unnamed(path, name) do
    {"NOTHING IS CHANGED YET. Next:\n" <>
       "1. Read #{path}, show the user what it says, and ask whether it is the index. STOP.\n" <>
       "2. If yes, ask them to open the vault settings of the Engram web app and set the index " <>
       "note name to #{name}. Every index of the vault then has that name.\n" <>
       "Never replace its text.",
     "#{path} is there, but this vault has no index name yet, so Engram shows it to no AI."}
  end

  # The first index made under the name Engram suggested for this vault makes it
  # the vault's. Only a vault with no name and no index: a name never changes by
  # itself, and a note that was already there never sets it.
  defp adopt(user, vault, path) do
    with name when is_binary(name) <- IndexName.suggested(Path.basename(path)),
         false <- chosen?(user, vault),
         ^name <- name_for(user, vault),
         {:ok, %{index_name: ^name}} <- Vaults.name_index(user, vault.id, name) do
      {:adopted,
       "Every index of this vault is now named #{name}, so AI finds it. Tell the user: they " <>
         "can change the name in the vault settings of the Engram web app."}
    else
      _ -> nil
    end
  end

  defp closest(_ask, _user, _vault, _folder, []), do: nil

  defp closest(ask, user, vault, folder, [closest | _]) do
    beside(user, vault, folder) <>
      ask <> "\n\n" <> render([closest], @save_bytes, @save_bytes)
  end

  # Closest first, so only the head can be the folder's own.
  defp own?([%{path: path} | _], folder) when is_binary(path),
    do: Helpers.extract_folder(path) == folder

  defp own?(_found, _folder), do: false

  defp ask("append_to_note", %{"created" => false}, _args),
    do:
      "This folder's index is below. If the text belongs in another note, move it: " <>
        "remove it here too."

  # With a base_hash the call replaced a note that was already placed.
  defp ask("write_note", _structured, %{"base_hash" => hash}) when hash not in [nil, ""], do: nil
  defp ask(_tool, _structured, _args), do: @fits

  # A save that made a folder names the ones already there: AI invents
  # `contacts` beside a `Contacts` it never looked for.
  defp beside(user, vault, folder) do
    since = DateTime.add(DateTime.utc_now(), -@new_folder_s)

    case Rows.beside_new(user, vault.id, folder, since, @folders) do
      nil ->
        ""

      {parent, names} ->
        where = if parent == "", do: "the vault", else: parent
        list = names |> Enum.sort() |> Enum.join(", ")
        some = if length(names) == @folders, do: "Some of the folders", else: "Folders"
        "This made a new folder. #{some} already in #{where}: #{list}.\n"
    end
  end

  # The indexes that apply to `folder`, closest first, blank ones left out.
  defp indexes(user, vault, folder) do
    paths = for level <- levels(folder), name <- names(vault), do: Path.join(level, name)

    for {path, fetch} <- Notes.get_notes_within(user, vault, paths, @read_bytes),
        text = index_text(fetch.()),
        do: %{path: path, text: text}
  end

  # The folder, then each one above it, then the vault's top.
  defp levels(folder) do
    parts = folder |> PathSanitizer.sanitize() |> String.split("/", trim: true)

    length(parts)..0//-1
    |> Enum.map(&(parts |> Enum.take(&1) |> Enum.join("/")))
    |> then(&(Enum.take(&1, @levels) ++ [""]))
    |> Enum.uniq()
  end

  defp index_text(:over_budget), do: "Not shown here. Read it with read_notes."

  defp index_text(%{content: content}) when is_binary(content) do
    {_frontmatter, body} = Frontmatter.split(content)
    body = String.trim(body)
    if body != "", do: body
  end

  defp index_text(_none), do: nil

  # The first paragraph that is not a heading, on one line.
  defp purpose(index) do
    # The start is enough, and a note can be megabytes.
    index
    |> String.byte_slice(0, 4 * @purpose_chars)
    |> String.split(~r/\R\s*\R/u, trim: true)
    |> Enum.find_value(fn block ->
      line =
        block
        |> String.split(~r/\R/u, trim: true)
        |> Enum.reject(&(&1 =~ ~r/^\#{1,6}\s/))
        |> Enum.map_join(" ", &String.trim/1)

      if line != "", do: line
    end)
  end

  # The most each may show so that all fit: what a short one leaves goes to
  # the longer ones.
  defp share(lengths) do
    lengths
    |> Enum.sort()
    |> Enum.reduce({@purpose_chars, length(lengths), 0}, fn size, {left, count, _share} ->
      share = div(left, count)
      {left - min(size, share), count - 1, share}
    end)
    |> elem(2)
  end

  # At the end of a sentence where there is one.
  defp shorten(purpose, max) do
    kept = Text.truncate(purpose, max)

    cond do
      kept == purpose -> purpose
      match = Regex.run(~r/^.*[.!?。](?=\s|$)/su, kept) -> hd(match) <> " ..."
      true -> kept <> "..."
    end
  end

  defp render(found, each, total) do
    {parts, _left} =
      Enum.flat_map_reduce(found, total, fn
        _index, left when left < @least_bytes ->
          {:halt, left}

        index, left ->
          text = cut(index.text, min(each, left))
          part = "Index for #{where(index.path)} (#{index.path}):\n#{text}"
          {[part], left - byte_size(text)}
      end)

    Enum.join(parts, "\n\n")
  end

  defp where(path) do
    case Helpers.extract_folder(path) do
      "" -> "the whole vault"
      folder -> folder
    end
  end

  defp cut(text, max) when byte_size(text) <= max, do: text

  defp cut(text, max) do
    head = String.byte_slice(text, 0, max)

    # At a line end when one is near; a paragraph can be one long line.
    kept =
      case :binary.matches(head, "\n") do
        [] -> head
        ends -> ends |> List.last() |> elem(0) |> line_end(head, max)
      end

    kept <> "\nCut here. Read the rest with read_notes."
  end

  defp line_end(at, head, max) when at * 4 >= max * 3, do: binary_part(head, 0, at)
  defp line_end(_at, head, _max), do: head
end
