defmodule Engram.VaultTree.Gate do
  @moduledoc """
  Bounds the paged tree reads on this node (`Engram.VaultTree`), two gates:

  * `:walk` (`:vault_tree_walk_gate`): the background reads, pages and changes.
  * `:children` (`:vault_tree_children_gate`): folders a person opened, so a
    click never queues behind a walk.

  Keyed by vault. A caller past `:acquire_timeout` ms, or a full queue, gets
  `{:error, {:rate_limited, retry_after_ms}}` and the client comes back.

  Test seam: `ServiceConfig.put_override(:vault_tree_walk_gate, gate: pid, ...)`.
  """

  alias Engram.ConcurrencyGate

  @type kind :: :walk | :children

  def child_spec(kind), do: %{id: name(kind), start: {__MODULE__, :start_link, [kind]}}

  def start_link(kind, opts \\ []) do
    Application.fetch_env!(:engram, config_key(kind))
    |> Keyword.merge(opts)
    |> ConcurrencyGate.start_per_user(name(kind))
  end

  @spec run(kind(), Ecto.UUID.t(), (-> result)) :: result | ConcurrencyGate.refusal()
        when result: var
  def run(kind, vault_id, fun),
    do: ConcurrencyGate.run_or_refuse(config_key(kind), name(kind), vault_id, fun)

  defp name(:walk), do: __MODULE__.Walk
  defp name(:children), do: __MODULE__.Children

  defp config_key(:walk), do: :vault_tree_walk_gate
  defp config_key(:children), do: :vault_tree_children_gate
end
