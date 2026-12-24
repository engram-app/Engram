defmodule Mix.Tasks.Engram.ProdShape do
  @shortdoc "Test env only: bring the test DB to prod's schema shape"
  @moduledoc "`Engram.ProdShape.apply!/1`, run by the `test` alias after `engram.migrate`."
  use Mix.Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.config", args)
    {:ok, _, _} = Ecto.Migrator.with_repo(Engram.Repo, &Engram.ProdShape.apply!/1)
    :ok
  end
end
