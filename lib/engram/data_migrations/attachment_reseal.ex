defmodule Engram.DataMigrations.AttachmentReseal do
  @moduledoc """
  Re-seals every live format 1 attachment as format 2, so a client can
  download it straight from storage (spec 2026-12-09 section 8 step 6;
  `Engram.Attachments.Reseal` does one file and says what is kept).

  A pass converts nothing itself. It starts the paced chain
  (`Engram.Workers.ResealAttachments`) when none is in flight and a live
  format 1 file is left, and is done when none is. The daily re-verify picks
  up files restored from the trash later. A complete walk that converted
  nothing (files whose bytes were already lost) closes the ledger too, and
  is not repeated for a day.

  Ships OFF: `enabled?/0` is the `attachment_reseal` service override,
  default false. `attachment_reseal_scope` is `admins` until set to `all`,
  so switching it on touches only admins' and operators' files first.
  `attachment_reseal_per_s` (default 1) is the pace in files a second.
  """
  @behaviour Engram.DataMigration

  alias Engram.Attachments.{Format, Reseal}
  alias Engram.Backfill.{IdWindows, Throttle, WalkMemo}
  alias Engram.DataMigrations
  alias Engram.ServiceConfig
  alias Engram.Workers.ResealAttachments

  @per_s 1
  @last_walk "attachment_reseal:last_walk"

  @impl true
  def name, do: "attachment_reseal"

  @impl true
  def version, do: 1

  @impl true
  def enabled?, do: ServiceConfig.get(:attachment_reseal, false) == true and not undo?()

  @doc """
  Is the undo on (`attachment_reseal_undo`, default off)? It holds this
  ledger as switched off does: no pass, and its stuck clock stands still.
  """
  @spec undo?() :: boolean()
  def undo?, do: ServiceConfig.get(:attachment_reseal_undo, false) == true

  @impl true
  def reverify?, do: true

  @doc "Whose files the re-seal takes: the `attachment_reseal_scope` override."
  @spec scope() :: :admins | :all
  def scope,
    do:
      if(ServiceConfig.get(:attachment_reseal_scope, "admins") == "all", do: :all, else: :admins)

  @doc "Files a second at most: the `attachment_reseal_per_s` override."
  @spec per_s() :: pos_integer()
  def per_s, do: Throttle.positive(:attachment_reseal_per_s, @per_s)

  @impl true
  def run_pass do
    cond do
      DataMigrations.jobs_in_flight?(ResealAttachments) ->
        {:more, chain: 1}

      WalkMemo.fruitless?(memo()) ->
        :done

      not left?() ->
        :done

      true ->
        {:ok, _} = Oban.insert(ResealAttachments.start())
        {:more, chain: 1}
    end
  end

  @doc "Records a complete walk of `scope` and how many files it converted."
  @spec walked(non_neg_integer()) :: :ok
  def walked(converted), do: WalkMemo.walked(memo(), converted)

  @doc """
  Files went back to format 1: whatever the last walk found and a closed
  ledger no longer hold, so the re-seal starts again once the undo is off.
  """
  @spec undone() :: :ok
  def undone do
    Enum.each([:admins, :all], &WalkMemo.forget(memo(&1)))
    DataMigrations.reopen(name(), version())
  end

  # Per scope: a fruitless `admins` walk says nothing about `all`.
  defp memo(scope \\ scope()), do: "#{@last_walk}:#{scope}"

  defp left? do
    scope = scope()

    {:ok, found?} =
      IdWindows.reduce_all(
        Format.live_whole_rows(),
        false,
        fn ids, ctx, _found? ->
          if Reseal.candidates(ids, ctx, scope) == [], do: {:cont, false}, else: {:halt, true}
        end,
        batch_size: 1_000,
        fun_in_tenant: false
      )

    found?
  end
end
