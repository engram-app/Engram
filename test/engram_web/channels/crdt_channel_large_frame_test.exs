defmodule EngramWeb.CrdtChannelLargeFrameTest do
  @moduledoc """
  The crdt channel process lets go of a large frame's bytes right after
  handling it, instead of at its 15 s idle hibernate.

  2026-12-13, prod: binary memory rose ~62 MB over 3 minutes of 0.5-0.8 MB
  crdt_create frames, then fell in one step. A channel in a first sync or an
  import is never idle for 15 s, so it never hibernated; it kept each frame's
  base64 payload, the decoded update and the encoded rows until a collection
  that an allocation-light handler rarely triggers.
  """
  use EngramWeb.ChannelCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Crypto, Repo, Vaults}
  alias Engram.Notes.CrdtBridge

  # Prose, so the Yjs update stays near the text size: ~600 KB of base64.
  @text_bytes 440_000

  setup do
    EngramWeb.RateLimiter.reset_buckets!()
    on_exit(fn -> EngramWeb.RateLimiter.clear_buckets!() end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Vaults.register_vault(user, "LargeFrame", Ecto.UUID.generate())

    {:ok, _, socket} =
      subscribe_and_join(
        user_socket(user),
        EngramWeb.CrdtChannel,
        "crdt:#{user.id}:#{vault.id}",
        %{"crdt_proto" => 2, "client_type" => "obsidian"}
      )

    Sandbox.allow(Repo, self(), socket.channel_pid)
    %{socket: socket}
  end

  test "a channel releases a large crdt_create right after replying", %{socket: socket} do
    b64 = genesis_b64(prose(@text_bytes))
    assert byte_size(b64) > 512_000

    ref =
      push(socket, "crdt_create", %{
        "doc_id" => Ecto.UUID.generate(),
        "path" => "Big.md",
        "b64" => b64
      })

    assert_reply ref, :ok, %{seeded: true}, 10_000

    bytes = held_settles_below(socket.channel_pid, div(byte_size(b64), 4))

    assert bytes < div(byte_size(b64), 4),
           "channel still holds #{bytes} bytes after a #{byte_size(b64)}-byte crdt_create"
  end

  defp prose(n) do
    line = "Lorem ipsum dolor sit amet, \"quoted\" [[Link]] #tag\n"
    binary_part(String.duplicate(line, div(n, byte_size(line)) + 1), 0, n)
  end

  defp genesis_b64(content) do
    doc = CrdtBridge.new_doc()
    :ok = CrdtBridge.ingest_plaintext(doc, content)
    {:ok, update} = Yex.encode_state_as_update(doc)
    {:ok, frame} = Yex.Sync.message_encode({:sync, {:sync_update, update}})
    Base.encode64(frame)
  end

  # Off-heap binary bytes `pid` still references (each binary once).
  defp held(pid) do
    {:binary, bins} = :erlang.process_info(pid, :binary)
    bins |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  end

  # Polls until `pid` holds less than `bound` bytes, well inside Phoenix's
  # 15 s channel hibernate; returns the last reading.
  defp held_settles_below(pid, bound, deadline_ms \\ 2_000) do
    stop = System.monotonic_time(:millisecond) + deadline_ms

    Stream.repeatedly(fn -> held(pid) end)
    |> Enum.reduce_while(nil, fn bytes, _ ->
      cond do
        bytes < bound -> {:halt, bytes}
        System.monotonic_time(:millisecond) > stop -> {:halt, bytes}
        true -> Process.sleep(25) && {:cont, bytes}
      end
    end)
  end
end
