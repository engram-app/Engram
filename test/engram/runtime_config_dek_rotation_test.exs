defmodule Engram.RuntimeConfigDekRotationTest do
  # An interrupted DEK rotation loses data (#3198), so only exactly `true`
  # allows one.
  use ExUnit.Case, async: true

  alias Engram.RuntimeConfig

  defp enabled?(value) do
    RuntimeConfig.dek_rotation_enabled?(fn "DEK_ROTATION_ENABLED" -> value end)
  end

  test "true allows a rotation" do
    assert enabled?("true")
  end

  for value <- [nil, "", "1", "TRUE", "True", "yes", "on", "false", " true", "true "] do
    test "#{inspect(value)} refuses" do
      refute enabled?(unquote(value))
    end
  end
end
