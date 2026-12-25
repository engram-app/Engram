defmodule EngramWeb.McpGetNotesMemoryTest do
  @moduledoc """
  The off-heap binary memory one large MCP `read_notes` reply costs its
  request process (`reports/2026-12-08-get-notes-binary-spike.md` in the
  workspace).

  Each request runs in a fresh process standing in for Bandit's keepalive
  connection process, which runs the request itself and collects only on
  its 5th next request or after 15 s idle. "Held" is the bytes of off-heap
  binaries that process references (`:erlang.process_info(pid, :binary)`,
  each binary once), the measure in `docs/context/process-binary-residency.md`.

  The process is spawned with a huge `min_bin_vheap_size` (and a roomy
  heap), so binary allocation never sets off a collection on its own: what
  the request leaves behind does not depend on when the runtime happens to
  collect.
  """
  use EngramWeb.ConnCase, async: true

  import Bitwise

  @size 2_000_000

  setup %{conn: conn} do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Memory Vault", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)

    {:ok, note} =
      Engram.Notes.upsert_note(
        user,
        vault,
        %{"path" => "Big/Note.md", "content" => body(@size), "mtime" => 1_000.0},
        actor: "api"
      )

    # `both` is the shape these two bound: one escaped body shared by two halves.
    args = %{"paths" => ["Big/Note.md"], "vault_id" => to_string(vault.id), "format" => "both"}

    %{
      conn: put_req_header(conn, "authorization", "Bearer #{api_key}"),
      args: args,
      id: "#{vault.id}/#{note.id}"
    }
  end

  # Markdown-shaped text: a `\n` (escaped in JSON) every ~60 bytes, quotes,
  # non-ASCII. Exactly `n` bytes, valid UTF-8 (the line is ASCII-cut safe).
  defp body(n) do
    line = "- a \"quoted\" item with [[Link]] and #tag, café 日本\n"
    whole = String.duplicate(line, div(n, byte_size(line)))
    whole <> String.duplicate("x", n - byte_size(whole))
  end

  defp get_notes(conn, args) do
    post(conn, "/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 7,
      "method" => "tools/call",
      "params" => %{"name" => "read_notes", "arguments" => args}
    })
  end

  defp held do
    {:binary, bins} = :erlang.process_info(self(), :binary)
    bins |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  end

  # Runs `fun` in a fresh process (see the moduledoc) that may use the
  # test's sandbox connection; returns what `fun` returns.
  defp in_request_process(fun) do
    parent = self()
    ref = make_ref()

    {pid, mref} =
      :erlang.spawn_opt(
        fn ->
          receive do
            {^ref, :go} -> send(parent, {ref, fun.()})
          end
        end,
        [:monitor, {:min_bin_vheap_size, 1 <<< 30}, {:min_heap_size, 1 <<< 20}]
      )

    Ecto.Adapters.SQL.Sandbox.allow(Engram.Repo, parent, pid)
    send(pid, {ref, :go})

    receive do
      {^ref, result} ->
        Process.demonitor(mref, [:flush])
        result

      {:DOWN, ^mref, :process, ^pid, reason} ->
        flunk("request process died: #{inspect(reason)}")
    after
      60_000 -> flunk("request process: no answer in 60 s")
    end
  end

  defp multiple(bytes), do: Float.round(bytes / @size, 2)

  # What the reply still references when it goes out (collected first, so
  # this is only what is live): before, the text block and the content were
  # each escaped on their own, two escaped copies of the body (~2.04x) plus
  # whatever plain copies were still referenced. Now one escaped body serves
  # both halves, and the plain text is no longer referenced by the reply.
  # Since replies are paged, that is one page of a large note.
  test "a large reply holds one escaped copy of the note body when it is sent", ctx do
    {at_send, status} =
      in_request_process(fn ->
        me = self()
        tag = make_ref()

        probe = fn conn ->
          :erlang.garbage_collect()
          send(me, {tag, held()})
          conn
        end

        conn = ctx.conn |> register_before_send(probe) |> get_notes(ctx.args)

        receive do
          {^tag, bytes} -> {bytes, conn.status}
        after
          0 -> {nil, conn.status}
        end
      end)

    assert status == 200
    assert is_integer(at_send), "the before_send probe did not run"
    IO.puts("read_notes #{@size} B: held at send #{multiple(at_send)}x the note")

    # The reply is one page of the note; the rest of its text must be gone.
    assert at_send < 0.2 * @size,
           "held #{at_send} B (#{multiple(at_send)}x) at send; one page is ~0.02x"
  end

  # After the send nothing refers to the request's binaries: the stored row,
  # the decrypted text, the escaped JSON. Before, they stayed pinned until
  # the connection process collected on its own (~4x the note and more);
  # now the reply is followed by one collection. The test adapter keeps the
  # sent body as `resp_body` (Bandit does not), so that one binary is not
  # counted.
  test "a large reply's binaries are released as soon as it is sent", ctx do
    # Each read opens the whole note and returns little of it.
    for extra <- [%{}, %{"format" => "text"}, %{"format" => "json"}, %{"outline" => true}] do
      after_send =
        in_request_process(fn ->
          conn = get_notes(ctx.conn, Map.merge(ctx.args, extra))
          200 = conn.status
          held() - byte_size(conn.resp_body)
        end)

      IO.puts("read_notes #{@size} B: held after send #{multiple(after_send)}x the note")

      assert after_send < 0.1 * @size,
             "#{inspect(extra)}: held #{after_send} B (#{multiple(after_send)}x) after the send"
    end
  end

  test "so are those of ChatGPT's fetch, which returns one part of the note", ctx do
    after_send =
      in_request_process(fn ->
        Engram.ServiceConfig.put_override(:mcp_search_fetch, true)
        conn = call_tool(ctx.conn, "fetch", %{"id" => ctx.id})
        200 = conn.status
        true = conn.resp_body =~ "next_id"
        held() - byte_size(conn.resp_body)
      end)

    assert after_send < 0.1 * @size, "held #{after_send} B after the send"
  end
end
