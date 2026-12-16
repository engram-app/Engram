defmodule Engram.Attachments.AttachmentTest do
  use ExUnit.Case, async: true

  alias Engram.Attachments.Attachment

  @base %{
    user_id: Ecto.UUID.generate(),
    vault_id: Ecto.UUID.generate(),
    content_hash: "h",
    mime_type: "application/pdf",
    size_bytes: 10,
    path_ciphertext: "pc",
    path_nonce: "pn",
    path_hmac: "ph"
  }

  @v2 %{
    encryption_version: 2,
    wrapped_file_key: "wk",
    file_key_nonce: "kn",
    upload_id: Ecto.UUID.generate(),
    segment_size: 8_388_608,
    segment_count: 2
  }

  defp changeset(attrs), do: Attachment.changeset(%Attachment{}, Map.merge(@base, attrs))

  test "v1 still requires content_nonce" do
    assert changeset(%{content_nonce: "n"}).valid?
    refute changeset(%{}).valid?
    refute changeset(%{encryption_version: 1, wrapped_file_key: "wk"}).valid?
  end

  test "v2 is valid with the five segmented fields and no content_nonce" do
    assert changeset(@v2).valid?
  end

  test "v2 is invalid when any segmented field is missing" do
    for field <- [:wrapped_file_key, :file_key_nonce, :upload_id, :segment_size, :segment_count] do
      refute changeset(Map.delete(@v2, field)).valid?, "missing #{field}"
    end
  end

  test "v2 rejects content_nonce, and other versions are rejected" do
    refute changeset(Map.put(@v2, :content_nonce, "n")).valid?
    refute changeset(%{encryption_version: 3, content_nonce: "n"}).valid?
  end

  test "v2 segment counts are positive" do
    refute changeset(%{@v2 | segment_count: 0}).valid?
    refute changeset(%{@v2 | segment_size: 0}).valid?
  end

  # Format 3 (spec 2026-12-16 section 8): the v2 segmented fields plus the
  # sealed index and the sealed size; formats 1 and 2 carry neither.
  @v3 Map.merge(@v2, %{encryption_version: 3, segment_index: "idx", sealed_size: 1234})

  test "v3 is valid with the segmented fields, segment_index and sealed_size" do
    assert changeset(@v3).valid?
  end

  test "v3 requires segment_index and sealed_size" do
    for field <- [:segment_index, :sealed_size] do
      refute changeset(Map.delete(@v3, field)).valid?, "missing #{field}"
      refute changeset(Map.put(@v3, field, nil)).valid?, "nil #{field}"
    end
  end

  test "v3 requires the segmented fields and rejects content_nonce" do
    for field <- [:wrapped_file_key, :file_key_nonce, :upload_id, :segment_size, :segment_count] do
      refute changeset(Map.delete(@v3, field)).valid?, "missing #{field}"
    end

    refute changeset(Map.put(@v3, :content_nonce, "n")).valid?
    refute changeset(%{@v3 | sealed_size: 0}).valid?
  end

  test "v1 and v2 require segment_index and sealed_size to be null" do
    for field <- [:segment_index, :sealed_size], value = Map.fetch!(@v3, field) do
      refute changeset(Map.put(@v2, field, value)).valid?, "v2 with #{field}"
      refute changeset(%{content_nonce: "n"} |> Map.put(field, value)).valid?, "v1 with #{field}"
    end
  end

  test "a format this release does not know is rejected" do
    refute changeset(%{@v3 | encryption_version: 4}).valid?
  end

  test "a v3 row turned v2 by a write that clears the index is valid" do
    row = struct(Attachment, Map.merge(@base, @v3))
    cs = Attachment.changeset(row, Map.merge(@v2, %{segment_index: nil, sealed_size: nil}))
    assert cs.valid?
  end
end
