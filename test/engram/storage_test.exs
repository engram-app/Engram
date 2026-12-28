defmodule Engram.StorageTest do
  use ExUnit.Case, async: true
  alias Engram.Storage

  describe "object_key/3" do
    test "keys by uuid under an objects/ namespace, independent of vault path" do
      uid = "11111111-1111-1111-1111-111111111111"
      vid = "22222222-2222-2222-2222-222222222222"
      att = "33333333-3333-3333-3333-333333333333"
      assert Storage.object_key(uid, vid, att) == "#{uid}/#{vid}/objects/#{att}"
    end

    test "two different uuids never collide even for the same future path" do
      uid = "u"
      vid = "v"
      refute Storage.object_key(uid, vid, "a") == Storage.object_key(uid, vid, "b")
    end
  end

  describe "user_prefixes/1" do
    @uid "11111111-1111-1111-1111-111111111111"

    test "covers every key builder that embeds a user id" do
      prefixes = Storage.user_prefixes(@uid)
      vid = "22222222-2222-2222-2222-222222222222"
      id = "33333333-3333-3333-3333-333333333333"

      keys = [
        Storage.object_key(@uid, vid, id),
        Storage.revision_key(@uid, vid, id, id),
        Storage.export_key(@uid, id, vid, 1, 1)
      ]

      for key <- keys do
        assert Enum.any?(prefixes, &String.starts_with?(key, &1)), "no prefix covers #{key}"
      end
    end

    test "every prefix ends in a slash, so one id can never match a longer one" do
      for prefix <- Storage.user_prefixes(@uid), do: assert(String.ends_with?(prefix, "/"))

      longer = @uid <> "0"
      refute Enum.any?(Storage.user_prefixes(@uid), &String.starts_with?("#{longer}/x", &1))
    end

    test "refuses nil, empty, and non-uuid ids instead of widening the prefix" do
      for bad <- [nil, "", "/", "abc", "exports", @uid <> "/"] do
        assert_raise FunctionClauseError, fn -> Storage.user_prefixes(bad) end
      end
    end

    test "normalizes case so an upper-case id cannot dodge the wipe" do
      assert Storage.user_prefixes(String.upcase(@uid)) == Storage.user_prefixes(@uid)
    end
  end

  describe "key_user_id/1" do
    @uid "11111111-1111-1111-1111-111111111111"

    test "reads the id back from every prefix and key of a user" do
      id = "33333333-3333-3333-3333-333333333333"

      keys =
        Storage.user_prefixes(@uid) ++
          [
            Storage.object_key(@uid, id, id),
            Storage.revision_key(@uid, id, id, id),
            Storage.export_key(@uid, id, id, 1, 1)
          ]

      for key <- keys, do: assert(Storage.key_user_id(key) == @uid, key)
    end

    # The orphan sweep deletes what this names, and `user_prefixes/1` raises
    # on an id it would not accept.
    test "is nil for a key that is no user's" do
      for key <- [
            "",
            "exports/",
            "revisions/notauuid/x",
            "mcp-widget/a.js",
            "aaaaaaaaaaaaaaaa/x",
            "other/#{@uid}/x",
            @uid,
            @uid <> "0/x"
          ],
          do: assert(Storage.key_user_id(key) == nil, key)
    end
  end

  describe "delete_user_blobs/2" do
    @uid "11111111-1111-1111-1111-111111111111"

    test "wipes every prefix, <user_id>/ last" do
      test_pid = self()

      delete = fn prefix ->
        send(test_pid, {:deleted, prefix})
        {:ok, 2}
      end

      assert {:ok, 6} = Storage.delete_user_blobs(@uid, delete)

      deleted =
        for _ <- Storage.user_prefixes(@uid) do
          assert_received {:deleted, prefix}
          prefix
        end

      assert Enum.sort(deleted) == Enum.sort(Storage.user_prefixes(@uid))
      assert List.last(deleted) == "#{@uid}/"
    end

    # A failed prefix stops the wipe, so what is left still names the user.
    test "keeps <user_id>/ when another prefix fails, so the sweep can retry" do
      test_pid = self()

      delete = fn prefix ->
        send(test_pid, {:deleted, prefix})
        if String.starts_with?(prefix, "revisions/"), do: {:error, :s3_down}, else: {:ok, 1}
      end

      assert {:error, "revisions/" <> _, :s3_down} = Storage.delete_user_blobs(@uid, delete)
      anchor = "#{@uid}/"
      refute_received {:deleted, ^anchor}
    end
  end

  # A storage key ends up in the S3 URL, and from there in ExAws's own log
  # line, S3 access logs, CDN logs and bucket listings — none of which any
  # call-site control in this codebase can reach. So the key itself must not be
  # able to carry a vault path.
  #
  # `Storage.key/3` built "user/vault/<cleartext path>" and was deleted. The
  # read path in `attachments.ex` used to rebuild it whenever `storage_key` was
  # nil, which meant a path key could be minted at READ time on a row that had
  # never had one.
  describe "keys cannot carry a vault path" do
    test "no path-derived key builder is exported" do
      refute function_exported?(Storage, :key, 3),
             "Storage.key/3 built a path-derived key and was deleted — do not reintroduce it"
    end

    # The property that matters, stated over the builder that remains: whatever
    # the note is called, the key is the same shape and holds no folder name.
    test "the key is unchanged by the attachment's path or title" do
      uid = Ecto.UUID.generate()
      vid = Ecto.UUID.generate()
      att = Ecto.UUID.generate()

      key = Storage.object_key(uid, vid, att)

      assert key == "#{uid}/#{vid}/objects/#{att}"
      refute key =~ "Medical"
      refute key =~ ".md"
      # Exactly three separators: user, vault, "objects", id. A path would add
      # one per folder.
      assert key |> String.graphemes() |> Enum.count(&(&1 == "/")) == 3
    end
  end
end

defmodule Engram.StorageDeleteKeysTest do
  # The storage adapter is global.
  use ExUnit.Case, async: false

  alias Engram.Storage
  alias Engram.Test.HookedStorage

  setup do
    HookedStorage.install()
    me = self()

    HookedStorage.hook({:delete, 1}, fn [key] ->
      send(me, {:delete, key})
      if key == "bad", do: {:error, :denied}, else: :ok
    end)
  end

  test "an outright failure fails every key without trying them one by one" do
    HookedStorage.hook({:delete_many, 1}, fn _ -> {:error, :down} end)

    assert {gone, failed} = Storage.delete_keys(["a", "b"])
    assert gone == MapSet.new()
    assert Enum.sort(failed) == [{"a", :down}, {"b", :down}]
    refute_received {:delete, _}
  end

  test "a partial delete tries each key and reports only what is left" do
    HookedStorage.hook({:delete_many, 1}, fn _ -> {:ok, 1} end)

    assert {MapSet.new(["a"]), [{"bad", :denied}]} == Storage.delete_keys(["a", "bad"])
    assert_received {:delete, "a"}
    assert_received {:delete, "bad"}
  end
end
