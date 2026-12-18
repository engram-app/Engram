defmodule Engram.Embedders.UsageLabelsTest do
  use ExUnit.Case, async: true

  alias Engram.Embedders.UsageLabels

  @none %{tier: :none, trigger: :none, actor: :none, merged: :none}

  test "labels are cleared after the block raises" do
    assert_raise RuntimeError, fn ->
      UsageLabels.with_labels(:free, :edit, fn -> raise "boom" end)
    end

    assert UsageLabels.current() == @none
  end

  test "nesting restores the outer labels" do
    UsageLabels.with_labels(:free, :edit, fn ->
      UsageLabels.with_labels(:paid, :retry, fn ->
        assert UsageLabels.current() == %{
                 tier: :paid,
                 trigger: :retry,
                 actor: :system,
                 merged: false
               }
      end)

      assert UsageLabels.current() == %{
               tier: :free,
               trigger: :edit,
               actor: :system,
               merged: false
             }
    end)

    assert UsageLabels.current() == @none
  end

  test "values outside the enums read :none" do
    UsageLabels.with_labels(:gold, "x", fn ->
      assert %{tier: :none, trigger: :none} = UsageLabels.current()
    end)
  end
end
