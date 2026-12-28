defmodule Engram.VaultTreeBudgetTest do
  # What one full page of the tree costs a web node. The whole-vault read it
  # replaces held hundreds of MB for one 64,000-folder vault and took prod down
  # (2026-12-23); a page must stay under 2 MB of heap and native memory, the
  # same in a vault of any size.
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Engram.{Crypto, Notes, ProcessPeak, QueryPlan, Repo, VaultTree}
  alias Engram.Crypto.{Envelope, NameKeys}
  alias Engram.Folders.Folder
  alias Engram.Notes.Note

  @budget 2 * 1024 * 1024

  setup do
    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    {:ok, note} =
      Notes.upsert_note(
        user,
        vault,
        %{"path" => "Seed/n.md", "content" => "x", "mtime" => 1.0},
        actor: "api"
      )

    {:ok, dek} = Crypto.get_dek(user)
    %{user: user, vault: vault, dek: dek, note: Repo.get!(Note, note.id, skip_tenant_check: true)}
  end

  # `n` copies of `row`, each named and sealed as its own.
  defp copies(row, n, dek, change) do
    schema = row.__struct__
    table = (Note == schema && :notes) || :folders
    fields = Map.take(row, schema.__schema__(:fields))

    1..n
    |> Stream.map(fn i ->
      id = Ecto.UUID.generate()
      aad = Crypto.aad_prefix(table, :name) <> Ecto.UUID.dump!(id)
      {ct, nonce} = Envelope.encrypt("a folder or note name #{i}", dek, aad)

      fields
      |> Map.merge(%{id: id, name_ciphertext: ct, name_nonce: nonce, dek_version: 2})
      |> Map.merge(change.(i))
    end)
    |> Stream.chunk_every(500)
    |> Enum.each(&Repo.insert_all(schema, &1, skip_tenant_check: true))
  end

  defp folders(ctx, n, extra \\ fn _ -> %{} end) do
    [folder] =
      Repo.all(from(f in Folder, where: f.vault_id == ^ctx.vault.id and f.id != ^ctx.vault.id),
        skip_tenant_check: true
      )

    copies(folder, n, ctx.dek, fn i ->
      hmac = :crypto.strong_rand_bytes(32)
      Map.merge(%{parent_id: folder.id, name_hmac: hmac, name_ci_hmac: hmac}, extra.(i))
    end)
  end

  # Without the per-row triggers, which take minutes at 100,000 rows; the seqs
  # they would set are set here.
  defp many_folders(ctx, n) do
    Repo.query!("SET LOCAL session_replication_role = replica")
    # Seqs after the ones the setup used.
    folders(ctx, n, &%{change_seq: &1 + 10})

    Repo.query!("UPDATE vaults SET change_seq = $1 WHERE id = $2", [
      n + 10,
      Ecto.UUID.dump!(ctx.vault.id)
    ])

    Repo.query!("SET LOCAL session_replication_role = origin")
  end

  defp notes(ctx, n) do
    head = Repo.with_tenant!(ctx.user.id, fn -> Engram.Vaults.raw_current_seq(ctx.vault.id) end)

    copies(ctx.note, n, ctx.dek, fn i ->
      # Unique per row.
      hmac = :crypto.strong_rand_bytes(32)
      nonce = :crypto.strong_rand_bytes(12)

      %{
        seq: head + i,
        path_hmac: hmac,
        name_hmac: hmac,
        path_nonce: nonce,
        name_stamp: NameKeys.stamp(nonce)
      }
    end)

    Repo.query!("UPDATE vaults SET change_seq = $1 WHERE id = $2", [
      head + n,
      Ecto.UUID.dump!(ctx.vault.id)
    ])
  end

  defp measure(fun) do
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :nif, :call, :stop]])
    %{result: {:ok, body}} = peak = ProcessPeak.run(fun, allow: [Repo])
    :telemetry.detach(ref)

    native =
      Stream.repeatedly(fn ->
        receive do
          {[:engram, :nif, :call, :stop], ^ref, m, _} -> m
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(& &1)
      |> Enum.map(&Map.get(&1, :native_peak_bytes, 0))
      |> Enum.max(fn -> 0 end)

    reply = body |> IO.iodata_to_binary() |> Jason.decode!()

    %{
      reply: reply,
      rows: length(reply["folders"]) + length(reply["notes"]),
      heap: peak.peak_bytes,
      native: native,
      ms: peak.us / 1_000,
      body: IO.iodata_length(body)
    }
  end

  # The middle of a few runs: one run can take an extra heap step (#3380), while
  # a page over budget in most runs still fails.
  defp typical(fun), do: median(for _ <- 1..5, do: measure(fun))

  defp median(runs),
    do: runs |> Enum.sort_by(&(&1.heap + &1.native)) |> Enum.at(div(length(runs), 2))

  defp assert_budget(cost) do
    assert cost.reply["skipped"] == 0
    assert cost.heap + cost.native <= @budget, inspect(Map.delete(cost, :reply), pretty: true)
  end

  test "a full page of folders, and one of notes, stay under 2 MB", ctx do
    folders(ctx, 750)
    notes(ctx, 1_250)

    # One reading, cold: a cost only the first request pays counts.
    first = measure(fn -> VaultTree.page(ctx.user, ctx.vault, nil) end)
    assert first.rows >= 499
    assert_budget(first)

    second = measure(fn -> VaultTree.page(ctx.user, ctx.vault, first.reply["next"]) end)
    third = typical(fn -> VaultTree.page(ctx.user, ctx.vault, second.reply["next"]) end)
    assert length(third.reply["notes"]) == 500
    assert_budget(third)
  end

  @tag :bench
  @tag timeout: 300_000
  test "a 100,000-folder vault", ctx do
    many_folders(ctx, 100_000)
    # The notes' triggers look folders up: plan them on what is there now.
    QueryPlan.fresh!("folders")
    notes(ctx, 3_000)
    for t <- ~w(folders notes), do: QueryPlan.fresh!(t)

    [%{id: seed}] =
      Repo.all(from(f in Folder, where: f.id == ^ctx.note.folder_ref_id), skip_tenant_check: true)

    reads = [
      first: fn -> VaultTree.page(ctx.user, ctx.vault, nil) end,
      changes: fn -> VaultTree.changes(ctx.user, ctx.vault, 0, nil) end,
      children: fn -> VaultTree.children(ctx.user, ctx.vault, [seed], nil) end
    ]

    for {name, fun} <- reads do
      _warm = measure(fun)
      runs = for _ <- 1..9, do: measure(fun)
      ms = runs |> Enum.map(& &1.ms) |> Enum.sort()
      one = median(runs)

      IO.puts(
        "BENCH #{name}: #{one.rows} rows, median #{Enum.at(ms, 4)} ms, worst #{List.last(ms)} ms, " <>
          "heap #{div(one.heap, 1024)} KiB, native #{div(one.native, 1024)} KiB, body #{div(one.body, 1024)} KiB"
      )

      assert_budget(one)
    end
  end
end
