defmodule Engram.Attachments.FormatTest do
  @moduledoc """
  `Engram.Attachments.Format` (spec 2026-12-16 section 8): the one place a
  format number is read, failing closed on a version this release does not
  know, and v1/v2 answers unchanged.
  """
  use ExUnit.Case, async: true

  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Format
  alias Engram.Attachments.Format.UnknownVersionError

  @v2 %Attachment{
    encryption_version: 2,
    wrapped_file_key: "wk",
    file_key_nonce: "kn",
    upload_id: "0b8ac2a8-0a43-4a5f-a6a0-5a7c1b2d3e4f",
    segment_size: 8_388_608,
    segment_count: 2,
    storage_key: "k",
    storage_version_id: "v",
    size_bytes: 9_000_000,
    content_nonce: nil
  }
  @v3 %{@v2 | encryption_version: 3, segment_index: <<1, 2, 3>>, sealed_size: 4_000_000}
  @v1 %Attachment{encryption_version: 1, content_nonce: "n"}

  test "version!/1 knows 1, 2 and 3 and raises on anything else" do
    assert Format.version!(@v1) == 1
    assert Format.version!(@v2) == 2
    assert Format.version!(@v3) == 3
    assert Format.version!(3) == 3

    for v <- [4, 0, nil, "3"] do
      assert_raise UnknownVersionError, fn -> Format.version!(v) end
      assert_raise UnknownVersionError, fn -> Format.version!(%{@v3 | encryption_version: v}) end
    end
  end

  test "segmented? and gated?" do
    refute Format.segmented?(@v1)
    assert Format.segmented?(@v2)
    assert Format.segmented?(@v3)
    refute Format.gated?(@v2)
    assert Format.gated?(@v3)
    assert_raise UnknownVersionError, fn -> Format.segmented?(4) end
  end

  test "queue_for puts v3 on its own lane and fails closed" do
    assert Format.queue_for(@v2) == "attachment_verify"
    assert Format.queue_for(@v3) == "attachment_verify_v3"
    assert_raise UnknownVersionError, fn -> Format.queue_for(4) end
  end

  test "target_fields: v3 adds the format and the index, never sealed_size" do
    assert Format.target_fields(@v2) == %{}
    assert Format.target_fields(@v3) == %{format: 3, segment_index: Base.encode64(<<1, 2, 3>>)}
  end

  test "row_attrs(2) clears the v3 columns; row_attrs(3) takes them from fields" do
    user = %{id: "u"}
    vault = %{id: "v"}
    v2 = Format.row_attrs(2, %{size_bytes: 1}, user, vault)
    assert %{encryption_version: 2, segment_index: nil, sealed_size: nil, content_nonce: nil} = v2

    v3 = Format.row_attrs(3, %{segment_index: "i", sealed_size: 9}, user, vault)
    assert %{encryption_version: 3, segment_index: "i", sealed_size: 9} = v3
  end

  test "content_columns copies what each format needs, v3 with its index" do
    assert Format.content_columns(@v1) == %{encryption_version: 1, content_nonce: "n"}

    v2 = Format.content_columns(@v2)
    assert v2.encryption_version == 2
    refute Map.has_key?(v2, :segment_index)

    v3 = Format.content_columns(@v3)
    assert %{encryption_version: 3, segment_index: <<1, 2, 3>>, sealed_size: 4_000_000} = v3
    assert v3.upload_id == @v3.upload_id

    assert_raise UnknownVersionError, fn ->
      Format.content_columns(%{@v3 | encryption_version: 4})
    end
  end

  test "stored_object carries the format and, for v3 only, the index" do
    assert %{format: 2, segment_index: nil, version_id: "v"} = Format.stored_object(@v2)
    assert %{format: 3, segment_index: <<1, 2, 3>>} = Format.stored_object(@v3)

    assert_raise UnknownVersionError, fn ->
      Format.stored_object(%{@v3 | encryption_version: 4})
    end
  end

  test "a v3 object without an index has no layout" do
    object = %{Format.stored_object(@v3) | segment_index: nil}
    assert Format.layout(object, <<0::256>>) == :error
  end

  test "v2 layout and slices are the stride they always were" do
    object = Format.stored_object(@v2)
    {:ok, layout} = Format.layout(object, <<0::256>>)

    for i <- 0..1 do
      assert Format.range(layout, i) ==
               Engram.Attachments.SegmentedCipher.segment_range(9_000_000, 8_388_608, i)
    end

    assert Format.whole_slices(object) ==
             Engram.Attachments.SegmentedCipher.slices(9_000_000, 8_388_608, 0, 8_999_999)

    assert Format.whole_slices(%{object | size_bytes: 0}) == [{0, 0, -1}]
  end
end
