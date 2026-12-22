defmodule Engram.Notes.NoteScan do
  @moduledoc """
  The shared frame of the read-only, operator-run note audits
  (`Engram.Notes.LineageAudit`, `Engram.Notes.BodyDriftAudit`): the
  maintenance-pool guard, one page of note ids with their owners loaded in
  batched reads, the per-note rescue, and option parsing. Each audit keeps
  only its own query filters and its per-note check.
  """
  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Repo
  alias Engram.Vaults.Vault

  @doc """
  `{:error, :no_maintenance_repo}` where RLS would silently hide every other
  tenant's row (no maintenance pool and tenancy enforced), else `:ok`.
  """
  @spec guard() :: :ok | {:error, :no_maintenance_repo}
  def guard do
    if Repo.maintenance() == Repo and Engram.Repo.TenancyGuard.enforced?(),
      do: {:error, :no_maintenance_repo},
      else: :ok
  end

  @doc """
  Runs `query` (selecting `{user_id, vault_id, note_id}`) on the maintenance
  pool and returns `{user, vault, note_id}`, each owner struct loaded once in
  two batched reads, never one per note. A user or vault gone mid-run is
  `nil`: the caller reports it `:owner_missing` rather than raising. The third
  element is passed through, so a caller may select more than the id there.
  """
  @spec owned(Ecto.Query.t()) :: [{User.t() | nil, Vault.t() | nil, term()}]
  def owned(query) do
    repo = Repo.maintenance()

    # `cross_tenant/1` is a no-op on the maintenance pool and load-bearing on
    # the `Repo` fallback (RLS not enforced), as in `OrphanSweep`.
    {rows, users, vaults} =
      Repo.cross_tenant(fn ->
        rows = repo.all(query)

        {rows, by_id(repo, User, Enum.map(rows, &elem(&1, 0))),
         by_id(repo, Vault, Enum.map(rows, &elem(&1, 1)))}
      end)

    Enum.map(rows, fn {u, v, id} -> {users[u], vaults[v], id} end)
  end

  defp by_id(repo, schema, ids) do
    ids = Enum.uniq(ids)
    repo.all(from(r in schema, where: r.id in ^ids)) |> Map.new(&{&1.id, &1})
  end

  @doc """
  `fun.()`, or `{:error, :error}` when it raises. Not swallowing: the caller
  counts the note unreadable and the run goes on, since one malformed note
  must not end a fleet-wide run. The exception stays out of results and
  logs: its message can carry decrypted bytes.
  """
  @spec safe((-> result)) :: result | {:error, :error} when result: term()
  def safe(fun) do
    fun.()
  rescue
    _ -> {:error, :error}
  end

  @doc """
  A positive integer option, else `default`. A non-positive interval would
  raise in `rem/2` outside `safe/1` and kill the whole run.
  """
  @spec positive(keyword(), atom(), pos_integer()) :: pos_integer()
  def positive(opts, key, default) do
    case Keyword.get(opts, key, default) do
      n when is_integer(n) and n > 0 -> n
      _ -> default
    end
  end
end
