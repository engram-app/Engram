defmodule Engram.Notes.DocUpdateDedupTest do
  use ExUnit.Case, async: true

  alias Engram.Crypto
  alias Engram.Notes.DocUpdateDedup

  defp ids, do: {Ecto.UUID.generate(), Ecto.UUID.generate()}

  describe "update_id/2" do
    test "accepts only the lowercase hex SHA-256 of b64" do
      b64 = Base.encode64("frame")
      id = Crypto.sha256_hex(b64)

      assert DocUpdateDedup.update_id(%{"update_id" => id}, b64) == id
      assert DocUpdateDedup.update_id(%{}, b64) == nil
      assert DocUpdateDedup.update_id(%{"update_id" => String.upcase(id)}, b64) == nil
      assert DocUpdateDedup.update_id(%{"update_id" => Crypto.sha256_hex("x")}, b64) == nil
      assert DocUpdateDedup.update_id(%{"update_id" => String.duplicate("a", 65)}, b64) == nil
      assert DocUpdateDedup.update_id(%{"update_id" => 1}, b64) == nil
    end
  end

  test "a remembered update hits for its own vault and note only" do
    {vault_id, note_id} = ids()
    epoch = DocUpdateDedup.epoch(note_id, "u1")
    :ok = DocUpdateDedup.remember(vault_id, note_id, "u1", epoch, "HEAD")

    assert DocUpdateDedup.lookup(vault_id, note_id, "u1") == {:ok, "HEAD"}
    assert DocUpdateDedup.lookup(vault_id, note_id, "u2") == :miss
    assert DocUpdateDedup.lookup(Ecto.UUID.generate(), note_id, "u1") == :miss
    assert DocUpdateDedup.lookup(vault_id, note_id, nil) == :miss
  end

  test "forget/1 invalidates every remembered update of the note" do
    {vault_id, note_id} = ids()
    epoch = DocUpdateDedup.epoch(note_id, "u1")
    :ok = DocUpdateDedup.remember(vault_id, note_id, "u1", epoch, "HEAD")

    :ok = DocUpdateDedup.forget([note_id])

    assert DocUpdateDedup.lookup(vault_id, note_id, "u1") == :miss
  end

  # The race the epoch exists for: an apply that STARTED before the note's
  # state was discarded finishes after it and remembers. Its row must not hit.
  test "an apply that straddles forget/1 is never a hit" do
    {vault_id, note_id} = ids()
    epoch = DocUpdateDedup.epoch(note_id, "u1")

    :ok = DocUpdateDedup.forget([note_id])
    :ok = DocUpdateDedup.remember(vault_id, note_id, "u1", epoch, "HEAD")

    assert DocUpdateDedup.lookup(vault_id, note_id, "u1") == :miss

    # Nor once a later apply minted a fresh epoch for the note.
    _ = DocUpdateDedup.epoch(note_id, "u2")
    assert DocUpdateDedup.lookup(vault_id, note_id, "u1") == :miss
  end

  test "a frame without an id is never remembered" do
    {vault_id, note_id} = ids()
    assert DocUpdateDedup.epoch(note_id, nil) == nil
    :ok = DocUpdateDedup.remember(vault_id, note_id, nil, nil, "HEAD")
    assert DocUpdateDedup.lookup(vault_id, note_id, nil) == :miss
  end
end
