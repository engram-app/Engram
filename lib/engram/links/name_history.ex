defmodule Engram.Links.NameHistory do
  @moduledoc """
  Which row a link named when it was written, from the renames since (#3456).

  Many rows can share the basename `x`, so what `[[x]]` meant depends on where
  all of them were at the time. The rename jobs still stored say where: the vault
  as it was just before the first rename after the link's time is the vault the
  link was written in, as far as that name goes. Judged against the paths of
  today instead, a link moves to whichever row a later rename left in the right
  place. Pure; `Workers.RewriteNoteLinks` reads the rows.
  """

  alias Engram.Links

  @type kind :: :note | :attachment

  @typedoc """
  One rename of a row: when, and the path it left. `path` is `:elsewhere` when that path has
  another basename, `:unknown` when it could not be read.
  """
  @type rename :: %{
          id: binary(),
          kind: kind(),
          at: DateTime.t(),
          path: String.t() | :elsewhere | :unknown
        }

  @opaque t :: %{
            now: %{binary() => {kind(), String.t()}},
            renames: %{binary() => [rename()]},
            created: %{binary() => DateTime.t()},
            times: [DateTime.t()]
          }

  @typedoc "The rows of the name at one time, indexed; `:unknown` when a path could not be read."
  @type rows ::
          %{notes: Links.candidate_index(), attachments: Links.candidate_index()} | :unknown

  @doc """
  The history of one basename. `now` holds the rows that have it now, `renames`
  every known rename of those rows and of the rows that left it, `created` when
  the renamed rows were created.
  """
  @spec new(%{binary() => {kind(), String.t()}}, [rename()], %{binary() => DateTime.t()}) :: t()
  def new(now, renames, created) do
    renames = Enum.sort_by(renames, & &1.at, DateTime)

    %{
      now: now,
      renames: Enum.group_by(renames, & &1.id),
      created: created,
      times: renames |> Enum.map(& &1.at) |> Enum.dedup()
    }
  end

  @doc "The time of the first rename after `written`, or nil."
  @spec first_after(t(), DateTime.t()) :: DateTime.t() | nil
  def first_after(%{times: times}, written), do: Enum.find(times, &after?(&1, written))

  @doc """
  The rows of the name just before the renames of time `at`, indexed for
  `meant/4`, or `:unknown` when the path of one of them is.
  """
  @spec before(t(), DateTime.t()) :: rows()
  def before(%{now: now, renames: renames, created: created}, at) do
    then =
      for {id, moves} <- renames,
          not after?(Map.get(created, id, at), at),
          # The first rename from then on left the path the row had then.
          %{kind: kind, path: path} <- moves |> Enum.find(&(not after?(at, &1.at))) |> List.wrap(),
          into: %{},
          do: {id, {kind, path}}

    late = for {id, _} <- renames, after?(Map.get(created, id, at), at), do: id
    rows = now |> Map.drop(late) |> Map.merge(then) |> Enum.sort()

    if Enum.any?(rows, fn {_id, {_kind, path}} -> path == :unknown end) do
      :unknown
    else
      of = fn wanted -> for {id, {^wanted, path}} when is_binary(path) <- rows, do: {id, path} end
      Links.index_candidate_sets(%{notes: of.(:note), attachments: of.(:attachment)})
    end
  end

  @doc """
  `{:ok, id}` of the row `target` names among `rows` (`before/2` of `at`), if
  that row was renamed at or after `at`. `:unknown` if it names no row, or one
  with no rename known: such a row may have come to its path unseen (a move by
  the Obsidian plugin leaves no job), after the link was written.
  """
  @spec meant(t(), rows(), DateTime.t(), String.t()) :: {:ok, binary()} | :unknown
  def meant(_history, :unknown, _at, _target), do: :unknown

  def meant(%{renames: renames}, rows, at, target) do
    with {_kind, id} <- Links.resolve_among(rows, target),
         true <- renames |> Map.get(id, []) |> Enum.any?(&(not after?(at, &1.at))) do
      {:ok, id}
    else
      _ -> :unknown
    end
  end

  defp after?(a, b), do: DateTime.compare(a, b) == :gt
end
