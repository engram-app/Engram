defmodule Engram.Vaults.WelcomeNote do
  @moduledoc """
  The sample note seeded into a newly created vault, so a first-run vault
  explains the web app instead of being empty.

  Seeded where a vault starts with nothing coming to fill it:
  `VaultsController.register` for every caller except the plugin, and the vault
  `Engram.Onboarding` makes for a connector signup. NOT for a vault the plugin
  registers, nor on `/link` (`DeviceAuthController.authorize`): those are about
  to receive the vault on disk, and a note already on the server turned the
  plugin's one-click first upload into a mixed preview (#2116).

  Not seeded from `Vaults.register_vault` itself, so its ~270 test callers keep
  registering empty vaults. Seeding in the context would also make `change_seq` and
  `usage_meters.notes_count` start at 1 for a "fresh" vault, which several tests
  correctly assert is 0.

  The prose is not load-bearing — edit it freely, but move the old
  `@template` into `@retired_templates` (the keyword index still has to
  recognise notes seeded from it). What IS pinned by
  `Engram.Vaults.WelcomeNoteTest`: the frontmatter block (the properties widget
  parses it), the absence of an H1 (the SPA's inline title already renders the
  filename as one), and the absence of markdown the web viewer does not render.
  Before adding a syntax here, check `frontend/src/viewer/reference/markdown-syntax.ts`
  — foldable callouts (`> [!tip]-`), `==highlight==`, raw HTML and `%%comments%%`
  are all deliberately unsupported. Footnotes render in Reading view but NOT in
  the editor (no node for them in @lezer/markdown's GFM bundle), so this note
  deliberately uses none — see docs/context/codemirror-footnote-options.md.
  """

  import Ecto.Query, only: [dynamic: 2]

  alias Engram.Logger.Metadata
  alias Engram.Notes
  alias Engram.Notes.Name

  require Logger

  @path "Welcome to Engram.md"

  # `~S` (no interpolation, no escapes) so the KaTeX backslashes and mermaid
  # braces survive verbatim. The date is substituted below rather than
  # interpolated for the same reason.
  @template ~S"""
  ---
  tags:
    - example
  created: {{created}}
  done: false
  ---

  ## Try these

  - [ ] Click this line. You're editing — no save button, it syncs as you type.
  - [ ] Type `[[` anywhere to link another note. That note gets a **Backlinks** entry pointing back here.
  - [ ] Add `#example` to any line. Tags filter across folders; a note can carry as many as you like.
  - [ ] Open **search** in the sidebar, then try a phrase you never typed — it matches meaning, not keywords.
  - [ ] Tick one of these boxes. Task lists are just `- [ ]`.

  ## Where your notes live

  ```mermaid
  flowchart LR
    O[Obsidian] <--> E[(Engram)]
    W[This web app] <--> E
    E <--> A[Claude, Cursor, ChatGPT]
  ```

  One vault, three doors. Edit in any of them and it shows up in the others — no export step, no second copy. Same files, same bytes.

  ## Properties

  The fields above this note's text are its [frontmatter](https://obsidian.md/help/properties): plain [YAML](https://learnxinyminutes.com/yaml/) in the file, editable fields here. To add them to a note that has none, type `---` on the very first line, or open the kebab menu (`⋮`) and pick **Add property**.

  | Type | Example |
  | --- | --- |
  | `text` | `status: draft` |
  | `list` | `tags: [example]` |
  | `number` | `priority: 2` |
  | `checkbox` | `done: false` |
  | `date` | `created: 2026-09-02` |
  | `datetime` | `due: 2026-09-02T17:00` |

  ## Reading, editing, and the source

  The ✏️ button in the header flips between editing and reading, and it shows the mode you are **in** — a pencil means you're editing, a book means you're reading. Flip back and you land in whichever editor you left, not a default.

  The kebab names all three, with the same icons, so you can jump straight to one:

  | Icon | Mode | What you get |
  | --- | --- | --- |
  | ✏️ | **Edit** | Live preview: `**bold**` becomes **bold** as you type. This is the default. |
  | `</>` | **Raw** | The plain source: `**bold**` stays `**bold**`, and the properties above turn back into YAML text. |
  | 📖 | **Reading** | Read-only. No cursor to nudge anything out of place. |

  > [!tip] Finish setup
  > The panel in the bottom right walks you through connecting Obsidian and your AI tools. It disappears once you're done. Full guides: [engram.page/docs](https://engram.page/docs)

  The rest of what you'd expect works too — ~~strikethrough~~, `inline code`, KaTeX like $e^{i\pi} + 1 = 0$, and fences with syntax highlighting:

  ```python
  def remember(thought: str) -> None:
      # Anything you write here, your AI tools can read.
      vault.write(thought)
  ```

  Delete this note whenever — it's only markdown.
  """

  # Every template a vault was seeded with before `@template`, newest
  # first, each verbatim. Changing the prose? Move the old `@template` here
  # and never drop one: a forgotten template's sections stop being
  # `seed_chunk?/1`, so their known words get keyword terms in every vault
  # seeded from it (security F3). `WelcomeNoteTest` pins each one's hash.
  # Seeded until #3036 (2026-12-17), when `tags` became a dash list (the
  # canonical frontmatter form). Verbatim: its hash is pinned.
  @retired_flow_tags ~S"""
  ---
  tags: [example]
  created: {{created}}
  done: false
  ---

  ## Try these

  - [ ] Click this line. You're editing — no save button, it syncs as you type.
  - [ ] Type `[[` anywhere to link another note. That note gets a **Backlinks** entry pointing back here.
  - [ ] Add `#example` to any line. Tags filter across folders; a note can carry as many as you like.
  - [ ] Open **search** in the sidebar, then try a phrase you never typed — it matches meaning, not keywords.
  - [ ] Tick one of these boxes. Task lists are just `- [ ]`.

  ## Where your notes live

  ```mermaid
  flowchart LR
    O[Obsidian] <--> E[(Engram)]
    W[This web app] <--> E
    E <--> A[Claude, Cursor, ChatGPT]
  ```

  One vault, three doors. Edit in any of them and it shows up in the others — no export step, no second copy. Same files, same bytes.

  ## Properties

  The fields above this note's text are its [frontmatter](https://obsidian.md/help/properties): plain [YAML](https://learnxinyminutes.com/yaml/) in the file, editable fields here. To add them to a note that has none, type `---` on the very first line, or open the kebab menu (`⋮`) and pick **Add property**.

  | Type | Example |
  | --- | --- |
  | `text` | `status: draft` |
  | `list` | `tags: [example]` |
  | `number` | `priority: 2` |
  | `checkbox` | `done: false` |
  | `date` | `created: 2026-09-02` |
  | `datetime` | `due: 2026-09-02T17:00` |

  ## Reading, editing, and the source

  The ✏️ button in the header flips between editing and reading, and it shows the mode you are **in** — a pencil means you're editing, a book means you're reading. Flip back and you land in whichever editor you left, not a default.

  The kebab names all three, with the same icons, so you can jump straight to one:

  | Icon | Mode | What you get |
  | --- | --- | --- |
  | ✏️ | **Edit** | Live preview: `**bold**` becomes **bold** as you type. This is the default. |
  | `</>` | **Raw** | The plain source: `**bold**` stays `**bold**`, and the properties above turn back into YAML text. |
  | 📖 | **Reading** | Read-only. No cursor to nudge anything out of place. |

  > [!tip] Finish setup
  > The panel in the bottom right walks you through connecting Obsidian and your AI tools. It disappears once you're done. Full guides: [engram.page/docs](https://engram.page/docs)

  The rest of what you'd expect works too — ~~strikethrough~~, `inline code`, KaTeX like $e^{i\pi} + 1 = 0$, and fences with syntax highlighting:

  ```python
  def remember(thought: str) -> None:
      # Anything you write here, your AI tools can read.
      vault.write(thought)
  ```

  Delete this note whenever — it's only markdown.
  """

  @retired_templates [@retired_flow_tags]

  @doc false
  @spec templates() :: [String.t(), ...]
  def templates, do: [@template | @retired_templates]

  @doc "Path of the seeded note, relative to the vault root."
  @spec path() :: String.t()
  def path, do: @path

  @doc """
  A `where` fragment matching every note of a vault except the seed, or nil
  when the user's filter key is unavailable (the seed cannot be recognised:
  every note is real). Binds the query's first source.

  The seed is the root note named exactly `path/0`: the `notes_name_live`
  slot (`vault_id`, `folder_ref_id`, `name_hmac`), case-sensitive like the
  old `path_hmac` match and unique, so the EXISTS over it reads at most two
  rows. It matches a keyless seed and one an earlier release wrote keyed
  (both carry `name_hmac`), and a user's own `Welcome to Engram.md` at the
  root (which takes the seed's slot) does not count either. A case variant
  such as `welcome to engram.md` is a real note. A row with no name or no
  folder reference counts as real.
  """
  @spec real_note(Engram.Accounts.User.t()) :: Ecto.Query.dynamic_expr() | nil
  def real_note(user) do
    case Engram.Crypto.dek_filter_key(user) do
      {:ok, filter_key} ->
        # The root row's id is the vault's id (`Engram.Folders.Rows.root_id/1`).
        seed = Name.hmac(filter_key, @path)

        dynamic(
          [n],
          is_nil(n.name_hmac) or is_nil(n.folder_ref_id) or n.name_hmac != ^seed or
            n.folder_ref_id != n.vault_id
        )

      _no_key ->
        nil
    end
  end

  @doc """
  The note body, with `date` stamped into the `created` property so a brand-new
  vault's first note doesn't open showing a hardcoded date from whenever this
  file was last edited.
  """
  @spec content(Date.t()) :: String.t()
  def content(date \\ Date.utc_today()) do
    String.replace(@template, "{{created}}", Date.to_iso8601(date))
  end

  @doc """
  True for a chunk whose keyword input is one of a seed template's sections.
  Security F3: seed (Welcome template) sections never carry keyword terms
  (the text is public, so its keyword fingerprints would line up per user
  with known words). Such a chunk is fed to the keyword index
  with no terms, at any path and whatever the rest of its note holds
  (`Engram.Indexing`); every other chunk gets its terms. The rule reads only
  the chunk's own text, so a point reused for the same text (an edit
  elsewhere, a rename, a move) never needs a re-feed.

  A frontmatter chunk matches with its `created` date, its `done` checkbox
  and an older seed's flow form of `tags` normalised (none is the user's own
  words); any other property makes it the user's. A body chunk matches
  with its task boxes ticked (`- [x]`): the note asks the user to tick
  one, and a tick is not the user's words either. The seed's inputs are
  parsed once per node, and a chunk is compared only against seed texts
  of its own byte size (a tick keeps the size), so only a chunk of a seed
  text's size is ever unticked.
  """
  @spec seed_chunk?(%{context_text: iodata()}) :: boolean()
  def seed_chunk?(%{kind: "frontmatter", context_text: text}),
    do: seed_text?(normalise_frontmatter(IO.iodata_to_binary(text)))

  def seed_chunk?(%{context_text: text}), do: seed_text?(text)

  defp seed_text?(text) do
    case Map.get(seed_texts(), IO.iodata_length(text)) do
      nil -> false
      texts -> MapSet.member?(texts, untick(IO.iodata_to_binary(text)))
    end
  end

  # Every task box back to `[ ]`. One byte for one byte (no `u` flag), so a
  # chunk keeps its byte size and its `seed_texts/0` bucket.
  defp untick(text), do: String.replace(text, ~r/^(\s*[-*+] )\[[^\]\s]\]/m, "\\1[ ]")

  # An open task box at the start of a line (`tick_variants/1`).
  defp box, do: ~r/^(\s*[-*+] )\[ \]/

  defp seed_texts do
    with nil <- :persistent_term.get({__MODULE__, :seed_texts}, nil) do
      by_size =
        for(
          template <- templates(),
          seeded = String.replace(template, "{{created}}", "2000-01-01"),
          variant <- tick_variants(seeded),
          %{context_text: text} = chunk <- Engram.Parsers.Markdown.parse(variant, @path),
          do: if(chunk.kind == "frontmatter", do: normalise_frontmatter(text), else: text)
        )
        |> Enum.map(&untick(IO.iodata_to_binary(&1)))
        |> Enum.group_by(&byte_size/1)
        |> Map.new(fn {size, texts} -> {size, MapSet.new(texts)} end)

      :persistent_term.put({__MODULE__, :seed_texts}, by_size)
      by_size
    end
  end

  # The seed plus copies with its boxes ticked: each box alone, and the
  # first 1..n together. A tick changes a section's bytes and so can flip
  # its content-defined merge boundary (1 text in 4), which joins or
  # splits chunks; `untick/1` makes the copies' texts equal. A section's
  # boundary reads only its own text, so with every box in one section
  # (today's template) reaching both of its states covers every layout.
  # Boxes in two or more sections can need joint states these copies miss;
  # the welcome_note_test that ticks every subset of boxes is the guard.
  # 2n + 1 parses (about 13 ms), once per node.
  defp tick_variants(seeded) do
    lines = String.split(seeded, "\n")
    boxes = for {l, i} <- Enum.with_index(lines), Regex.match?(box(), l), do: i
    tick = fn ids -> Enum.map_join(Enum.with_index(lines), "\n", &tick_line(&1, ids)) end

    singles = for i <- boxes, do: tick.([i])
    prefixes = for n <- 2..length(boxes)//1, do: tick.(Enum.take(boxes, n))
    Enum.uniq([seeded | singles ++ prefixes])
  end

  defp tick_line({line, i}, ids),
    do: if(i in ids, do: String.replace(line, box(), "\\1[x]"), else: line)

  defp normalise_frontmatter(text) do
    text
    |> String.replace(~r/^created: \d{4}-\d{2}-\d{2}$/m, "created: D")
    |> String.replace(~r/^done: (?:true|false)$/m, "done: B")
    # The template is canonical (#3036: lists are dash lists, as Obsidian
    # writes them); a welcome note seeded before then still holds the flow
    # form, so it is read as the canonical one.
    |> String.replace(~r/^tags: \[example\]$/m, "tags:\n  - example")
  end

  @doc """
  Writes the welcome note into `vault`.

  Best-effort by design: a failure is logged and swallowed. The vault has
  already committed by the time this runs, so raising here would 500 a request
  whose real work succeeded — and a vault missing its sample note is recoverable
  in a way a caller that believes vault creation failed is not.
  """
  @spec seed(Engram.Accounts.User.t(), Engram.Vaults.Vault.t()) :: :ok
  def seed(user, vault) do
    do_seed(user, vault)
  rescue
    # `upsert_note` does not only return tagged errors — it RAISES on a decrypt
    # failure, a Repo/Postgrex error and a couple of `{:ok, _} =` matches. The
    # vault row has already committed by the time we get here, so letting any of
    # those escape 500s a request whose real work succeeded. That is the exact
    # failure this function exists to avoid, so the rescue has to be as wide as
    # the swallow the docstring promises.
    error ->
      Logger.warning(
        "welcome note seed raised",
        Metadata.with_category(:warning, :lifecycle,
          user_id: user.id,
          vault_id: vault.id,
          reason: Metadata.safe_reason(error)
        )
      )

      :ok
  end

  defp do_seed(user, vault) do
    attrs = %{
      "path" => @path,
      "content" => content(),
      "mtime" => :os.system_time(:second) / 1
    }

    # `announce_vault_populated: false` is load-bearing: this write is note #1,
    # so without it the seed itself satisfies the 0->1 probe behind the
    # `vault_populated` event and forwards the onboarding and /link waiting
    # screens before the user's real first sync has pushed anything.
    case Notes.upsert_note(user, vault, attrs,
           announce_vault_populated: false,
           actor: "system"
         ) do
      {:ok, _note} ->
        :ok

      other ->
        Logger.warning(
          "welcome note seed failed",
          Metadata.with_category(:warning, :lifecycle,
            user_id: user.id,
            vault_id: vault.id,
            reason: seed_reason(other)
          )
        )

        :ok
    end
  end

  # `safe_reason/1` on the whole tuple renders a bare ":error" — every failure
  # shape `upsert_note/4` returns is `{:error, _}` or `{:error, _, _}`, so
  # unwrap one level to reach the tag that names what actually went wrong.
  defp seed_reason({:error, reason}), do: Metadata.safe_reason(reason)
  defp seed_reason({:error, reason, _}), do: Metadata.safe_reason(reason)
end
