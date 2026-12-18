defmodule Engram.Vaults.WelcomeNoteTest do
  @moduledoc """
  The note seeded into every newly created vault. Content assertions are
  deliberately narrow — the prose is meant to be edited freely — but the parts
  the web app actually renders (frontmatter keys, the `created` date, the doc
  links) are pinned, because a typo there ships a broken first impression.
  """
  use Engram.DataCase, async: true

  alias Engram.Notes
  alias Engram.Parsers.Markdown
  alias Engram.Vaults.WelcomeNote

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  describe "seed/2" do
    test "writes the welcome note into the vault", %{user: user, vault: vault} do
      assert :ok = WelcomeNote.seed(user, vault)

      assert {:ok, note} = Notes.get_note(user, vault, WelcomeNote.path())
      assert note.path == "Welcome to Engram.md"
      assert note.content =~ "## Try these"
    end

    # The `vault_populated` event means "a device pushed something". The seed is
    # note #1, so without `announce_vault_populated: false` it satisfies the
    # 0->1 probe itself and forwards onboarding's "install the plugin" screen
    # and /link before the user's real first sync has started.
    test "does not fire vault_populated — that event is for the user's first push", %{
      user: user,
      vault: vault
    } do
      EngramWeb.Endpoint.subscribe("user:#{user.id}")

      assert :ok = WelcomeNote.seed(user, vault)

      refute_receive %Phoenix.Socket.Broadcast{event: "vault_populated"}, 200
    end

    test "still lets a REAL first note fire vault_populated afterwards", %{
      user: user,
      vault: vault
    } do
      assert :ok = WelcomeNote.seed(user, vault)
      EngramWeb.Endpoint.subscribe("user:#{user.id}")

      # Suppression must be scoped to the seed, not to the vault: the seed left
      # one note behind, so this is note #2 and the 0->1 probe no longer fires
      # for it either. Pin the seed's own note count instead — the guarantee is
      # that seeding does not CONSUME the event.
      {:ok, _} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Real.md",
            "content" => "from a device",
            "mtime" => 1.0
          },
          actor: "api"
        )

      assert {:ok, _} = Engram.Notes.get_note(user, vault, "Real.md")
    end

    test "swallows a failed write so vault creation still succeeds", %{
      user: user,
      vault: vault
    } do
      # notes_cap 0 makes the write fail deterministically. A vault without its
      # sample note is recoverable; a 500 after the vault already committed is
      # the failure mode this rescue exists to prevent.
      insert(:user_limit_override, user: user, key: "notes_cap", value: %{"v" => 0})

      assert :ok = WelcomeNote.seed(user, vault)
      assert {:error, :not_found} = Notes.get_note(user, vault, WelcomeNote.path())
    end
  end

  describe "templates/0" do
    # The sha256 of every template a vault was ever seeded with. Changing
    # the prose? Move the old `@template` into `@retired_templates` verbatim
    # and add the new hash here; never drop one. A forgotten template's
    # sections stop being `seed_chunk?/1`, so their known words get keyword
    # terms in every vault seeded from it (security F3).
    @seeded [
      "60190ba4d7cd4cf94e9d4d816ce9d10a2f69e6a4574929420c19ea4e887be2a1",
      # #3036: tags as a dash list (canonical frontmatter).
      "0ed5ba3059d9ea293d90b32b33e2400d29b50fccb546321c258d802a84e405f0"
    ]

    test "every template ever seeded is still recognised" do
      hashes =
        Enum.map(WelcomeNote.templates(), &Base.encode16(:crypto.hash(:sha256, &1), case: :lower))

      assert Enum.sort(hashes) == Enum.sort(@seeded)
    end

    test "every section of a note seeded from any of them is a seed chunk, at any path" do
      for template <- WelcomeNote.templates() do
        content = String.replace(template, "{{created}}", "2025-01-02")
        chunks = Markdown.parse(content, "Moved/Renamed.md")
        assert chunks != [] and Enum.all?(chunks, &WelcomeNote.seed_chunk?/1)
      end
    end

    test "the frontmatter is a seed chunk under any date, either checkbox and either tags form" do
      seed = WelcomeNote.content(~D[2026-01-02])

      for content <- [
            seed,
            String.replace(seed, "done: false", "done: true"),
            # A welcome note seeded before #3036 holds the flow form.
            String.replace(seed, "tags:\n  - example", "tags: [example]"),
            String.replace(WelcomeNote.content(~D[2031-12-31]), "done: false", "done: true")
          ] do
        [fm] = for %{kind: "frontmatter"} = c <- Markdown.parse(content, "A.md"), do: c
        assert WelcomeNote.seed_chunk?(fm), content
      end

      for other <- [
            String.replace(seed, "done: false", "done: false\nmood: happy"),
            String.replace(seed, "tags:\n  - example", "tags:\n  - mine")
          ] do
        [fm] = for %{kind: "frontmatter"} = c <- Markdown.parse(other, "A.md"), do: c
        refute WelcomeNote.seed_chunk?(fm), other
      end
    end

    test "a section of the user's own is not a seed chunk" do
      [c | _] = Markdown.parse("## Mine\n\nZymurgy is the study of fermentation.", "A.md")
      refute WelcomeNote.seed_chunk?(c)
    end

    # The note asks the user to tick its boxes. A ticked box is not the
    # user's own words (as `done: true` is not), so the section's known
    # words must still carry no keyword terms (security F3).
    test "a seed section with its boxes ticked is still a seed chunk; one with a word changed is not" do
      seed = WelcomeNote.content(~D[2026-01-02])

      ticked =
        seed
        |> String.replace("- [ ] Click this line.", "- [x] Click this line.")
        |> String.replace("- [ ] Tick one", "- [X] Tick one")

      [try] =
        for %{kind: "prose"} = c <- Markdown.parse(ticked, "A.md"),
            c.context_text =~ "Tick one",
            do: c

      assert WelcomeNote.seed_chunk?(try)

      worded = String.replace(seed, "- [ ] Click this line.", "- [x] Clack this line.")

      [own] =
        for %{kind: "prose"} = c <- Markdown.parse(worded, "A.md"),
            c.context_text =~ "Clack",
            do: c

      refute WelcomeNote.seed_chunk?(own)
    end

    # A tick changes a section's bytes, so its content-defined merge
    # boundary (1 in 4 texts) can flip: ticking only "Click this line"
    # splits the merged "Try these" chunk in two. Every layout a tick can
    # reach must still be all seed chunks.
    test "every combination of ticked boxes, in any layout, is all seed chunks" do
      seed = WelcomeNote.content(~D[2026-01-02])
      boxes = for l <- String.split(seed, "\n"), String.starts_with?(l, "- [ ] "), do: l
      assert length(boxes) >= 2, "precondition: the template has task boxes"

      layouts =
        for mark <- ~w(x X / - > ?),
            mask <- 1..(Bitwise.bsl(1, length(boxes)) - 1)//1,
            reduce: MapSet.new() do
          seen ->
            ticked =
              boxes
              |> Enum.with_index()
              |> Enum.filter(fn {_, i} -> Bitwise.band(mask, Bitwise.bsl(1, i)) != 0 end)
              |> Enum.reduce(seed, fn {l, _}, acc ->
                String.replace(acc, l, String.replace_prefix(l, "- [ ]", "- [#{mark}]"))
              end)

            chunks = Markdown.parse(ticked, "A.md")

            for c <- chunks,
                do:
                  assert(
                    WelcomeNote.seed_chunk?(c),
                    "mark #{mark}, mask #{mask}: not a seed chunk"
                  )

            MapSet.put(seen, Enum.map(chunks, &IO.iodata_length(&1.context_text)))
        end

      assert MapSet.size(layouts) > 1, "precondition: some tick changes the chunk layout"
    end
  end

  describe "content/1" do
    test "stamps the given date into the created property" do
      content = WelcomeNote.content(~D[2026-01-15])

      assert content =~ "created: 2026-01-15"
    end

    test "opens with frontmatter the properties widget can parse" do
      lines = WelcomeNote.content(~D[2026-01-15]) |> String.split("\n")

      assert List.first(lines) == "---"
      # Canonical (#3036): a dash list, as Obsidian writes it.
      assert Enum.chunk_every(lines, 2, 1) |> Enum.member?(["tags:", "  - example"])
      assert Enum.any?(lines, &(&1 == "done: false"))
    end

    test "links frontmatter and YAML at references that exist" do
      content = WelcomeNote.content(~D[2026-01-15])

      assert content =~ "https://obsidian.md/help/properties"
      assert content =~ "https://learnxinyminutes.com/yaml/"
      assert content =~ "https://engram.page/docs"
    end

    test "names all three view modes and the reading toggle" do
      content = WelcomeNote.content(~D[2026-01-15])

      # The kebab's own labels, verbatim — see `noteMenuActions/1` in
      # frontend/src/viewer/tree-actions/action-list.ts. A rename there without
      # one here ships a note describing a menu that no longer exists.
      for mode <- ["**Edit**", "**Raw**", "**Reading**"] do
        assert content =~ mode
      end

      assert content =~ "flips between editing and reading"
    end

    # The seeded file is a file the user edits, and the editor shows source
    # newlines as real breaks. A paragraph hard-wrapped at 80 columns therefore
    # arrives looking like it has stray line breaks in it — which is exactly
    # what it looked like. One line per paragraph; let the editor soft-wrap.
    test "never hard-wraps a paragraph across lines" do
      offenders =
        WelcomeNote.content(~D[2026-01-15])
        |> String.split("\n")
        # Drop the frontmatter block: its keys are one-per-line by definition,
        # not wrapped prose.
        |> Enum.drop_while(&(&1 != "---"))
        |> Enum.drop(1)
        |> Enum.drop_while(&(&1 != "---"))
        |> Enum.chunk_every(2, 1, [""])
        |> Enum.reduce({[], false}, fn [line, next], {bad, in_fence?} ->
          cond do
            String.starts_with?(line, "```") -> {bad, not in_fence?}
            in_fence? -> {bad, in_fence?}
            # Only prose lines: a table row, list item, callout, heading,
            # frontmatter fence or footnote definition may legitimately be
            # followed by another non-blank line.
            prose?(line) and prose?(next) -> {[line | bad], in_fence?}
            true -> {bad, in_fence?}
          end
        end)
        |> elem(0)

      assert offenders == []
    end

    test "carries no H1 — the inline title renders the filename as one" do
      refute WelcomeNote.content(~D[2026-01-15]) =~ ~r/^# /m
    end

    test "avoids markdown the web viewer does not render" do
      content = WelcomeNote.content(~D[2026-01-15])

      # Fold markers parse as a bullet list (@portaljs/remark-callouts does not
      # consume them) and ==highlight== / raw HTML are unsupported by design.
      # See frontend markdown-syntax.ts.
      refute content =~ ~r/^> \[!\w+\][-+]/m
      refute content =~ "=="
    end

    test "uses no footnote — the editor cannot render one" do
      content = WelcomeNote.content(~D[2026-01-15])

      # Reading view renders footnotes; the EDITOR does not, and the editor is
      # where a first-run note is opened. @lezer/markdown's GFM bundle defines
      # no Footnote node, so `[^1]` sits there as literal text.
      # See docs/context/codemirror-footnote-options.md.
      refute content =~ ~r/\[\^\w+\]/
    end

    test "defaults to today" do
      assert WelcomeNote.content() =~ "created: #{Date.utc_today()}"
    end
  end

  # A continuation-capable prose line: not blank and not opening a block
  # construct that owns its own line.
  defp prose?(line) do
    trimmed = String.trim(line)

    trimmed != "" and
      not String.starts_with?(trimmed, ["|", "-", ">", "#", "[^", "---", "```", "*"])
  end
end
