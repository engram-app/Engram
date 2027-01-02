defmodule Engram.Paddle.Amount do
  @moduledoc "Paddle sends amounts as strings in the currency's smallest unit."

  @doc "The amount as an integer, or `:error` unless the whole string is one."
  @spec parse(term()) :: {:ok, integer()} | :error
  def parse(amount) when is_binary(amount) do
    case Integer.parse(amount) do
      {minor, ""} -> {:ok, minor}
      _ -> :error
    end
  end

  def parse(_amount), do: :error
end
