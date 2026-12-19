defmodule Engram.KeyRing do
  @moduledoc """
  Key rotation by overlap: a token verifies when ANY configured key accepts
  it, so a rotation lists the old and new keys side by side for a grace
  window and drops the old one after.

  `verify/2` tries keys in order and stops at the first that verifies, so
  list the key most tokens use first. Keys are `{label, key}` pairs (the
  label says which key matched, for a log line; never log the key) or bare
  keys, labelled by position. `nil` and `""` keys are skipped, so an unset
  optional env var needs no special case at the call site.
  """

  @type label :: term()
  @type key :: binary() | nil

  @spec verify([{label(), key()} | key()], (binary() -> {:ok, value} | term())) ::
          {:ok, value, label()} | :error
        when value: term()
  def verify(keys, verify_fun) when is_list(keys) and is_function(verify_fun, 1) do
    keys
    |> Enum.with_index()
    |> Enum.find_value(:error, fn {entry, index} ->
      {label, key} = labelled(entry, index)

      with true <- is_binary(key) and key != "",
           {:ok, value} <- verify_fun.(key) do
        {:ok, value, label}
      else
        _ -> nil
      end
    end)
  end

  @doc "The endpoint's `secret_key_base`, the one key Phoenix tokens sign with."
  @spec secret_key_base() :: binary()
  def secret_key_base, do: Application.fetch_env!(:engram, EngramWeb.Endpoint)[:secret_key_base]

  @doc """
  The `secret_key_base` ring for `verify/2`: the current key, then the
  optional `SECRET_KEY_BASE_PREVIOUS` (nil, so skipped, when unset).
  """
  @spec secret_key_bases() :: [current: binary(), previous: binary() | nil]
  def secret_key_bases,
    do: [
      current: secret_key_base(),
      previous: Application.get_env(:engram, :secret_key_base_previous)
    ]

  defp labelled({label, key}, _index), do: {label, key}
  defp labelled(key, index), do: {index, key}
end
