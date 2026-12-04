defmodule Engram.Links.LinkKeysIndexTest do
  # The `*_link_keys_stale_index`es inline the Unicode version `Engram.Links`
  # stamps keys with. After an Elixir upgrade moves it, reads stay correct
  # but stop using these indexes, so this fails until a migration rebuilds
  # them with the new literal.
  use Engram.DataCase, async: true

  alias Engram.Links

  test "the stale-key partial indexes match the current link keys version" do
    literal = "\\x" <> Base.encode16(Links.link_keys_version(), case: :lower)

    %{rows: rows} =
      Repo.query!("""
      SELECT indexname, indexdef FROM pg_indexes
      WHERE indexname IN ('attachments_link_keys_stale_index',
                          'note_links_link_keys_stale_index')
      """)

    assert length(rows) == 2

    for [name, def] <- rows do
      assert def =~ literal, "#{name} predicate lacks #{literal}: #{def}"
    end
  end

  # Since release O a note resolves by basename alone and its stamp is NULL
  # (`Links.note_keys/0`): nothing reads these, and kept they would index
  # every note.
  test "notes carry no link-key stale index" do
    %{rows: rows} =
      Repo.query!("""
      SELECT indexname FROM pg_indexes
      WHERE indexname IN ('notes_link_keys_stale_index', 'notes_link_keys_stale')
      """)

    assert rows == []
  end
end
