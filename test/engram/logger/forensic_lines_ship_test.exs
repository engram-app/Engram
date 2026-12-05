defmodule Engram.Logger.ForensicLinesShipTest do
  # Lines operators rely on for forensics are info in a category Fluent Bit does
  # not ship (:sync, :data). They only reach Loki, and survive ShipFilter, with
  # the per-entry marker.
  #
  # Runtime: the real `Folders.Wire.apply_op/4` emits `folder_op` into a probe
  # handler that has ShipFilter installed, as prod does with
  # LOG_DROP_UNSHIPPED=true. A static scan of the source passed while the
  # line was still dropped on staging, so this drives the real call.
  #
  # async: false: installs a :logger handler and lowers the global level.
  use Engram.DataCase, async: false

  alias Engram.{Crypto, Vaults}
  alias Engram.Folders.Wire
  alias Engram.Logger.{Metadata, ShipFilter}

  require Logger

  defmodule ProbeHandler do
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:formatted, event})
  end

  @handler :forensic_lines_probe

  setup do
    previous = Logger.level()
    Logger.configure(level: :info)
    :ok = :logger.add_handler(@handler, ProbeHandler, %{config: %{pid: self()}})
    :ok = ShipFilter.install(@handler)

    on_exit(fn ->
      _ = :logger.remove_handler(@handler)
      Logger.configure(level: previous)
    end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Vaults.register_vault(user, "Mine", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  # Matches on our own vault_id so a concurrent emitter cannot satisfy it.
  defp reached_handler?(message, vault_id) do
    receive do
      {:formatted, %{msg: {:string, ^message}, meta: %{vault_id: ^vault_id}}} -> true
    after
      300 -> false
    end
  end

  test "folder_op from Folders.Wire passes the filter", %{user: user, vault: vault} do
    # A refused frame still logs one folder_op line: the record of the attempt.
    assert {:error, "bad_frame"} = Wire.apply_op(user, vault, %{"op" => "nope"}, nil)
    assert reached_handler?("folder_op", vault.id), "folder_op was dropped by ShipFilter"
  end

  test "a plain info :sync line is still dropped", %{vault: vault} do
    Logger.info("plain sync line", Metadata.with_category(:info, :sync, vault_id: vault.id))
    refute reached_handler?("plain sync line", vault.id)
  end

  # The other forensic lines sit deep in heal, relocate and audit paths that
  # need blob and CRDT fixtures to reach; a source check keeps the marker on.
  @lines [
    {"lib/engram/notes.ex", ~s("note_id_relocated")},
    {"lib/engram/attachments.ex", ~s("attachment blob healed from client")},
    {"lib/engram/notes/lineage_audit.ex", ~s("lineage audit progress")},
    {"lib/engram/workers/reconcile_attachment_blobs.ex",
     ~s("attachment reconcile: bucket versions unavailable)},
    {"lib/engram/workers/reconcile_attachment_blobs.ex",
     ~s("attachment blobs restored from bucket versions")}
  ]

  for {file, msg} <- @lines do
    test "#{msg} in #{file} carries the ship marker" do
      [_, rest] = unquote(file) |> File.read!() |> String.split(unquote(msg), parts: 2)
      call = rest |> String.split("Logger.", parts: 2) |> hd()
      assert call =~ "ship_to_loki", "#{unquote(msg)} would be dropped by ShipFilter"
    end
  end
end
