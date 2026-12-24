defmodule Engram.Notes.TreeGate do
  @moduledoc """
  Bounds whole-vault tree builds (`GET /api/vault/tree`) on this node: one per
  vault, `:limit` in total (`config :engram, :vault_tree_gate`).

  A build holds every row of the vault, the decrypted tree and the encoded
  body. A client that refreshes faster than the build finishes used to stack
  them (three at once for one vault, up to 28 s each, prod 2026-12-23), because
  a request whose client left still runs to the end.

  A caller waits up to `:acquire_timeout` ms, then builds anyway
  (`Engram.ConcurrencyGate.run_open/5`): a tree that never loads is worse than
  one more copy. Never call it inside a transaction: the wait would hold the
  connection.
  """
  alias Engram.ConcurrencyGate

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc "Start the gate from `config :engram, :vault_tree_gate`; `opts` win (tests)."
  def start_link(opts \\ []) do
    config = Keyword.merge(config(), opts)

    ConcurrencyGate.start_link(
      limit: Keyword.fetch!(config, :limit),
      per_key: Keyword.fetch!(config, :per_vault),
      max_waiting: Keyword.fetch!(config, :max_waiting),
      name: Keyword.get(config, :name, __MODULE__)
    )
  end

  @doc "Run `fun`, one tree build of `vault_id`, in a slot. `gate:` another gate (tests)."
  @spec run(Ecto.UUID.t(), (-> result), keyword()) :: result when result: var
  def run(vault_id, fun, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, Keyword.fetch!(config(), :acquire_timeout))
    gate = Keyword.get(opts, :gate, __MODULE__)
    ConcurrencyGate.run_open(gate, vault_id, timeout, "vault tree", fun)
  end

  defp config, do: Application.fetch_env!(:engram, :vault_tree_gate)
end
