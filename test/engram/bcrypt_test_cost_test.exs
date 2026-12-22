defmodule Engram.BcryptTestCostTest do
  use ExUnit.Case, async: true

  test "the cheap bcrypt cost is set for tests and nowhere else" do
    assert Application.get_env(:bcrypt_elixir, :log_rounds) == 4

    setters =
      for f <- Path.wildcard("config/*.exs"), File.read!(f) =~ ~r/bcrypt_elixir|log_rounds/, do: f

    assert setters == ["config/test.exs"]
  end
end
