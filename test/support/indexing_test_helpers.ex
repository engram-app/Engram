defmodule Engram.IndexingTestHelpers do
  @moduledoc """
  Shared setup for tests that drive `Engram.Indexing` passes.

  Every pass now reads and fills the per-user vector cache
  (`Engram.Indexing.VectorCache`) and applies the owner's per-note points cap,
  so a test that needs a text sent to the embedder again, or a note indexed
  one point a chunk, says so with these.
  """

  @doc """
  Empties the vector cache, so every text a pass does not reuse from its own
  rows is sent to the embedder (as if never embedded for this user).
  """
  def clear_vector_cache, do: Engram.Repo.query!("DELETE FROM embedding_cache")

  @doc """
  Runs `fun` with plan limits unenforced: no per-note points cap, so a note
  indexes one point a chunk. Restores enforcement (on in `config/test.exs`).
  """
  def without_limits(fun) do
    Application.put_env(:engram, :limits_enforced, false)

    try do
      fun.()
    after
      Application.put_env(:engram, :limits_enforced, true)
    end
  end

  @doc """
  `count` chunk rows on filler notes, so the account already holds them.
  One filler per 30,000 rows: `position` is a smallint, unique per note.
  Generated in SQL: 100,000 rows through `insert_all` outlive the timeout.
  """
  def seed_points(user, vault, count) do
    for n <- 0..div(count - 1, 30_000) do
      size = min(30_000, count - n * 30_000)
      filler = Engram.Fixtures.insert_note!(user, vault, %{path: "Filler#{n}.md", content: "x"})

      {:ok, _} =
        Engram.Repo.with_tenant(user.id, fn ->
          Engram.Repo.query!(
            """
            INSERT INTO chunk_points
              (note_id, user_id, position, char_start, char_end, point_id)
            SELECT $1, $2, g, 0, 1, gen_random_uuid()
            FROM generate_series(1, $3) g
            """,
            [
              Ecto.UUID.dump!(filler.id),
              Ecto.UUID.dump!(user.id),
              size
            ]
          )

          # As every chunk writer does, in the same transaction.
          _ = Engram.Indexing.ChunkRows.recount!([filler.id])
        end)
    end

    :ok
  end

  # A note's misses past one pass's embed budget finish over several passes
  # (`{:error, :embed_continues}`, EmbedNote snoozes and runs the next).
  @max_passes 20

  @doc """
  Runs `fun` (one index pass) again while it returns
  `{:error, :embed_continues}`, at most #{@max_passes} times, and returns
  every pass's result in order: the last is the one that finished (or the
  last continue, if the cap hit). `fun` may return `{result, extra}` to keep
  per-pass data alongside; `result` is what is checked.
  """
  def index_passes(fun) do
    Enum.reduce_while(1..@max_passes, [], fn _, acc ->
      pass = fun.()
      if continues?(pass), do: {:cont, [pass | acc]}, else: {:halt, [pass | acc]}
    end)
    |> Enum.reverse()
  end

  @doc "The result of the pass that finished (`index_passes/1`'s last)."
  def until_done(fun), do: fun |> index_passes() |> List.last()

  defp continues?({:error, :embed_continues}), do: true
  defp continues?({{:error, :embed_continues}, _extra}), do: true
  defp continues?(_), do: false
end
