defmodule Engram.MoveClash do
  @moduledoc """
  Whether an op that moves several items at once lands one of them on a path
  another of them leaves. Such an op is refused: the change feed would carry a
  live row and a tombstone for one path, and a device that applies the
  tombstone last deletes the live item's file.

  Names that differ only by case are one file on macOS and Windows, so they
  clash too. A step that changes only the case of a path (`Foo` to `foo`)
  leaves its exact path, but not that file.
  """

  alias Engram.Casefold

  @doc """
  The id of the first item of `landings` (`{path, id}`, where each item ends
  up) on a path another item leaves in `steps` (`{from, to, id}`), or nil. In
  memory: a step can leave a path no row holds yet.
  """
  @spec find([{String.t(), id}], [{String.t(), String.t(), id}]) :: id | nil when id: term()
  def find(landings, steps) do
    left =
      for {from, to, id} <- steps,
          from != to,
          file = Casefold.downcase(from),
          key <- if(file == Casefold.downcase(to), do: [from], else: [from, {:file, file}]),
          do: {key, id}

    left = Enum.group_by(left, &elem(&1, 0), &elem(&1, 1))

    Enum.find_value(landings, fn {path, id} ->
      [path, {:file, Casefold.downcase(path)}]
      |> Enum.flat_map(&Map.get(left, &1, []))
      |> Enum.any?(&(&1 != id))
      |> then(&if(&1, do: id))
    end)
  end
end
