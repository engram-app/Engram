defmodule Engram.Notes.NoteScan do
  @moduledoc """
  The shared frame of the walks over every note (`Engram.Notes.LineageAudit`,
  `Engram.Notes.BodyDriftAudit`, `Engram.Notes.BodyKeep`): the
  maintenance-pool guard, one page of note ids with their owners loaded in
  batched reads, the pressure gate and hooks, the per-note read and rescue,
  and option parsing. Each walk keeps only its own query filters and its
  per-note check.
  """
  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Backfill.Throttle
  alias Engram.Logger.Metadata
  alias Engram.Notes.{Note, NoteBody}
  alias Engram.Repo
  alias Engram.Vaults.Vault

  require Logger

  @hold_ms 5_000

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

  @doc """
  Before each page: wait while the app pool queues or a long transaction is
  open (`Engram.Backfill.Throttle.pressure/0`, the gate of every paced
  backfill). `:stop` when a hook ends the hop meanwhile, `{:late, reason}`
  when `by` has passed (nil: never). `label` starts its log line.
  """
  @spec hold(keyword(), String.t(), DateTime.t() | nil) :: :ok | :stop | {:late, atom()}
  def hold(opts, label, by \\ nil) do
    case Throttle.pressure() do
      nil ->
        :ok

      reason ->
        if by && DateTime.compare(DateTime.utc_now(), by) != :lt,
          do: {:late, reason},
          else: wait(opts, label, by, reason)
    end
  end

  defp wait(opts, label, by, reason) do
    Logger.info("#{label} holding", Metadata.with_category(:info, :data, reason: reason))
    Process.sleep(Keyword.get(opts, :hold_ms, @hold_ms))
    if go_on?(opts), do: hold(opts, label, by), else: :stop
  end

  @doc "Whether neither hook ends the hop: `continue?:` (true) and `stop?:` (false)."
  @spec go_on?(keyword()) :: boolean()
  def go_on?(opts), do: asked?(opts, :continue?, true) and not asked?(opts, :stop?, false)

  @doc "The answer of the 0-arity hook `hook`, `default` without one."
  @spec asked?(keyword(), atom(), boolean()) :: boolean()
  def asked?(opts, hook, default), do: Keyword.get(opts, hook, fn -> default end).()

  @doc "The whole row of one note, live or trashed, read as its owner."
  @spec read_note(User.t() | nil, Vault.t() | nil, Ecto.UUID.t()) ::
          Note.t() | {:error, :owner_missing | :not_found}
  def read_note(user, vault, _note_id) when is_nil(user) or is_nil(vault),
    do: {:error, :owner_missing}

  def read_note(user, vault, note_id) do
    Repo.with_tenant!(user.id, fn ->
      from(n in Note, where: n.id == ^note_id and n.vault_id == ^vault.id and n.kind == "note")
      |> NoteBody.select_note()
      |> Repo.one()
    end) || {:error, :not_found}
  end

  @doc """
  Whether a note that did not read was hard-deleted since its page. Asked on
  the maintenance pool, so a row only hidden from its tenant stays an error.
  """
  @spec gone?(Ecto.UUID.t()) :: boolean()
  def gone?(note_id) do
    row = from(n in Note, where: n.id == ^note_id and n.kind == "note")

    safe(fn -> Repo.cross_tenant(fn -> Repo.maintenance().exists?(row) end) end) == false
  end
end
