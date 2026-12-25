defmodule Engram.DataMigrations.CanvasShape do
  @moduledoc """
  F4 sweep (docs/context/rest-canvas-empty-on-device.md): every live `.canvas`
  room in the right shape, and its `notes.content` projected from it, so the
  rooms no device opens heal too. Per note, `Engram.Notes.CanvasHeal.heal_swept/3`:

    * `text_seeded`: JSON in the room's Y.Text (the pre-codec REST/MCP/web
      write). History snapshot of the body, then the JSON's missing elements
      into the maps and the text cleared (never a delete), then a checkpoint.
    * `body_seeded`: a board only `content_ct` holds, beside a doc that never
      held an op (#3136). History snapshot, the doc seeded, then a checkpoint.
    * `reprojected`: a plugin canvas whose `notes.content` is "" (the old
      structural checkpoint never projected it). A checkpoint writes it.

  A `text_seeded` board whose two copies contradict is skipped and counted
  `conflict_skipped` (`CanvasHeal`); it does not hold the ledger open.

  A note with a live room is left for a later pass (a detached checkpoint
  would race the room). A note counts as fixed
  only once the checkpoint committed it.

  A canvas is only known by its encrypted path, so the walk reads every live
  AAD-bound note with CRDT state and decrypts the path of each (the body only
  for canvases): `IdWindows.heal_pass/4` over `notes` by primary key, on the
  maintenance pool on SaaS (per tenant elsewhere), 200-id windows. A pass
  stops after the window that reaches 500 heals (so at most 699). Brakes: the
  database pressure gate (`Engram.Backfill.Throttle.pressure/0`) before a pass,
  each window and each heal, and a pause after each heal, which pushes the board
  to the vault's devices and, if its text changed, queues its embed. Idempotent: a healed room has no text and a projected row
  a body, so `:done` is the first complete walk that fixes nothing.

  Kill switch: `enabled?/0` is the `canvas_shape_heal` service override,
  the same switch as the bind-time heal (`CanvasHeal.enabled?/0`), DEFAULT
  OFF: prod needs the owner's yes. Counter:
  `engram_prom_ex_notes_canvas_healed_total{kind, source="sweep"}`.
  """
  @behaviour Engram.DataMigration

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Backfill.{IdWindows, Throttle}
  alias Engram.Crypto
  alias Engram.Crypto.RotationGate
  alias Engram.DataMigrations.IndexVersions
  alias Engram.Notes.{CanvasHeal, Note}
  alias Engram.Repo

  @batch 200
  @max_fixed 500
  @pause_ms 200

  @impl true
  def name, do: "canvas_shape"

  @impl true
  def version, do: 1

  @doc "Kill switch for the sweep AND the bind-time heal: `canvas_shape_heal` (default OFF)."
  @impl true
  def enabled?, do: Engram.ServiceConfig.get(:canvas_shape_heal, false) == true

  @impl true
  def run_pass, do: run_pass([])

  @doc false
  def run_pass(opts) do
    case Throttle.pressure() do
      nil -> walk(opts)
      _held -> {:more, rows: 0}
    end
  end

  defp walk(opts) do
    IdWindows.heal_pass(name(), Note, &heal_window/2,
      batch_size: Keyword.get(opts, :batch, @batch),
      max_fixed: Keyword.get(opts, :max_fixed, @max_fixed),
      fun_in_tenant: false
    )
  end

  @doc "Live, AAD-bound notes among `ids` that hold CRDT state: the canvas candidates."
  @spec candidates([Ecto.UUID.t()]) :: Ecto.Query.t()
  def candidates(ids) do
    ids
    |> IndexVersions.live_notes()
    |> where([n], not is_nil(n.crdt_state_nonce))
    |> where([n], n.dek_version == ^Crypto.row_version_aad_bound())
    |> select([n], {n.id, n.user_id, n.vault_id})
  end

  @doc "Heals the canvases among `ids`. Returns `{fixed, left?}`."
  @spec heal_window([Ecto.UUID.t()], IdWindows.ctx()) :: {non_neg_integer(), boolean()}
  def heal_window(ids, ctx) do
    # Held: the window's work is left, so the walk comes round again.
    if Throttle.pressure(), do: {0, true}, else: heal_ids(ids, ctx)
  end

  defp heal_ids(ids, ctx) do
    by_user = ids |> read(ctx) |> Enum.group_by(&elem(&1, 1), &{elem(&1, 0), elem(&1, 2)})
    users = Map.new(owners(Map.keys(by_user)), &{&1.id, &1})

    Enum.reduce(by_user, {0, false}, fn {user_id, notes}, {fixed, left} ->
      {f, l} = heal_user(Map.get(users, user_id), notes)
      {fixed + f, left or l}
    end)
  end

  # Fleet walk on the maintenance pool; a per-user walk inside that tenant.
  defp read(ids, %{repo: repo, user_id: nil}), do: repo.all(candidates(ids))

  defp read(ids, %{user_id: user_id}),
    do: Repo.with_tenant!(user_id, fn -> Repo.all(candidates(ids)) end)

  defp owners([]), do: []
  defp owners(user_ids), do: Repo.all(from(u in User, where: u.id in ^user_ids))

  # A window can hold 200 canvases: the gate is asked before each heal too.
  defp heal_one(user, vault_id, note_id) do
    if Throttle.pressure(), do: :left, else: CanvasHeal.heal_swept(user, vault_id, note_id)
  end

  defp heal_user(user, notes) do
    case RotationGate.run(fn -> heal_gated(user, notes) end) do
      # What was healed before the refusal stays; the pass comes again.
      {:error, :rotation_in_progress} -> {0, true}
      result -> result
    end
  end

  defp heal_gated(user, notes) do
    with %User{} = user <- user,
         :ok <- RotationGate.check_user(user) do
      canvases = MapSet.new(CanvasHeal.canvases(user, Enum.map(notes, &elem(&1, 0))))

      notes
      |> Enum.filter(&MapSet.member?(canvases, elem(&1, 0)))
      |> Enum.reduce({0, false}, fn {id, vault_id}, {fixed, left} ->
        case heal_one(user, vault_id, id) do
          :fixed ->
            Process.sleep(Application.get_env(:engram, :canvas_heal_pause_ms, @pause_ms))
            {fixed + 1, left}

          :ok ->
            {fixed, left}

          :left ->
            {fixed, true}
        end
      end)
    else
      nil -> {0, false}
      {:error, :rotation_in_progress} -> {0, true}
    end
  end
end
