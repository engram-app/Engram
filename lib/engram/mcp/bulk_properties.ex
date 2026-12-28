defmodule Engram.MCP.BulkProperties do
  @moduledoc """
  One property change over up to 20 notes (`update_frontmatter` with `paths`).
  Behind `mcp_bulk_properties`.

  A first call writes nothing: it answers what each note would change, and a
  `preview_id`. A second call with that id applies it. The id names the notes'
  exact text and the change, so if either moved on, nothing is written and the
  answer is a new preview. Each write also carries its note's hash, for an edit
  that lands between that check and the write.

  The reply to the second call has the values from before, since a vault may
  keep no history to undo from.
  """

  alias Engram.MCP.{FieldTable, Items, ToolError}
  alias Engram.Notes
  alias Engram.Notes.FrontmatterEdit

  # Whole notes are read, so a call's share of memory is bounded.
  @read_bytes 10_000_000
  @properties 10
  @value_chars 100
  # A client shows its model only the start of a result over 50,000 characters
  # (`ReplySizeTest`), and with it goes the id or the old values.
  @reply_bytes 40_000

  def enabled?, do: Engram.ServiceConfig.get(:mcp_bulk_properties, false) == true

  @doc """
  `write` changes one note: `write.(path, base_hash)`, in the shape of a tool's
  own reply.
  """
  @spec run(map(), map(), map(), FrontmatterEdit.ops(), (String.t(), String.t() -> term())) ::
          {:ok, String.t(), map()} | {:error, ToolError.t()}
  def run(user, vault, args, ops, write) do
    with :ok <- allowed(args),
         {:ok, paths} <- Items.batch(args["paths"]),
         {:ok, names} <- names(ops),
         :ok <- fits(ops, length(paths)) do
      plans = plans(user, vault, Enum.uniq(paths), ops, names)
      id = preview_id(vault, plans, ops)

      cond do
        not Enum.any?(plans, &match?({:change, _, _, _}, &1)) -> nothing(plans)
        args["preview_id"] == id -> apply_all(plans, write)
        true -> preview(plans, id, args["preview_id"])
      end
    end
  end

  defp allowed(args) do
    if args["path"] || args["base_hash"],
      do: ToolError.error(:invalid_arguments, "With paths, leave out path and base_hash."),
      else: :ok
  end

  defp names(ops) do
    names =
      Enum.uniq(Map.keys(ops.set) ++ ops.unset ++ Map.keys(ops.add) ++ Map.keys(ops.remove))

    cond do
      names == [] ->
        ToolError.error(:invalid_arguments, "Name a property in set, unset, add or remove.")

      length(names) > @properties ->
        ToolError.error(
          :invalid_arguments,
          "With paths, change at most #{@properties} properties at a time."
        )

      true ->
        {:ok, names}
    end
  end

  # The new values are in the reply once per note.
  defp fits(ops, count) do
    if byte_size(Engram.Json.encode!(ops)) * count <= @reply_bytes,
      do: :ok,
      else:
        ToolError.error(
          :invalid_arguments,
          "These values are too long for #{count} notes at once. Pass fewer paths."
        )
  end

  # ---- what would change ---------------------------------------------------

  # `{:change, path, hash, [{name, before, after}]}`, `{:same, path, hash}` or
  # `{:refused, path, why}` for each path, in order.
  defp plans(user, vault, paths, ops, names) do
    # One note's text at a time: only its few values are kept.
    user
    |> Notes.get_notes_within(vault, paths, @read_bytes)
    |> Enum.map_reduce(0, fn {path, fetch}, bytes ->
      plan = plan(path, fetch.(), ops, names)
      size = max(byte_size(Engram.Json.encode!(item(plan))), byte_size(line(plan)))

      if match?({:change, _, _, _}, plan) and bytes + size > @reply_bytes,
        do:
          {{:refused, path, "too long to show with the others; change it alone, with path"},
           bytes},
        else: {plan, bytes + size}
    end)
    |> elem(0)
  end

  defp plan(path, %{content: text, content_hash: hash}, ops, names) when is_binary(text) do
    with true <- FrontmatterEdit.takes?(path) || {:error, "it has no properties"},
         {:ok, new} <- FrontmatterEdit.apply(text, ops) do
      if new == text,
        do: {:same, path, hash},
        else: {:change, path, hash, differences(text, new, names)}
    else
      {:error, why} -> {:refused, path, why}
    end
  end

  defp plan(path, nil, _ops, _names), do: {:refused, path, "there is no note here"}

  defp plan(path, :over_budget, _ops, _names),
    do: {:refused, path, "too large to change with the others; change it alone, with path"}

  defp plan(path, _unreadable, _ops, _names), do: {:refused, path, "it could not be read"}

  defp differences(old, new, names) do
    {old, new} = {FrontmatterEdit.properties(old), FrontmatterEdit.properties(new)}

    # `:none` is no such property; nil is one left blank.
    for name <- names,
        Map.fetch(old, name) != Map.fetch(new, name),
        do: {name, Map.get(old, name, :none), Map.get(new, name, :none)}
  end

  # Only what a second call must find unchanged. No secret: it guards against a
  # moved note, not against a caller, who may write these notes anyway.
  defp preview_id(vault, plans, ops) do
    seen = for {:change, path, hash, _} <- plans, do: {path, hash}

    {to_string(vault.id), seen, ops}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 22)
  end

  # ---- replies -------------------------------------------------------------

  defp nothing(plans) do
    text = "Nothing to change.\n" <> Enum.map_join(plans, "\n", &line/1)

    if Enum.all?(plans, &match?({:refused, _, _}, &1)),
      do: ToolError.error(:invalid_arguments, text),
      else: {:ok, text, %{"results" => Enum.map(plans, &item/1)}}
  end

  defp preview(plans, id, given) do
    count = Enum.count(plans, &match?({:change, _, _, _}, &1))
    why = if given, do: "That preview no longer fits the notes or the change. ", else: ""

    text =
      "#{why}Nothing is written yet. This would change #{count} of #{length(plans)} notes:\n" <>
        Enum.map_join(plans, "\n", &line/1) <>
        "\nShow this to the user and wait for a yes. To apply it, repeat the call with preview_id #{id}."

    # Some clients show the model this half only (Claude Code), so it says so too.
    next =
      "#{why}Nothing is written yet. Show the user these changes and wait for a yes. " <>
        "To apply them, repeat the call with preview_id."

    {:ok, text, %{"preview_id" => id, "results" => Enum.map(plans, &item/1), "next" => next}}
  end

  defp apply_all(plans, write) do
    {changes, rest} = Enum.split_with(plans, &match?({:change, _, _, _}, &1))
    by_path = Map.new(changes, &{elem(&1, 1), &1})

    changes
    |> Enum.map(&elem(&1, 1))
    |> Items.each_path(fn path ->
      {:change, _path, hash, _} = change = by_path[path]

      with {:ok, _text, _payload} <- write.(path, hash),
           do: {:ok, "Changed " <> String.trim_leading(line(change), "- "), item(change)}
    end)
    |> with_before(by_path)
    |> with_rest(rest)
  end

  # A write that crashed may have landed, so its old values are named too.
  defp with_before({:ok, text, %{"results" => results} = payload}, by_path) do
    results =
      Enum.map(results, fn
        %{"ok" => false, "error_code" => "version_conflict"} = result ->
          result

        %{"ok" => false, "path" => path} = result ->
          Map.put(result, "before", item(by_path[path])["before"])

        result ->
          result
      end)

    {:ok, text, %{payload | "results" => results}}
  end

  defp with_before(error, _by_path), do: error

  defp with_rest({:ok, text, %{"results" => results} = payload}, rest) do
    text = Enum.join([text | Enum.map(rest, &line/1)], "\n")
    {:ok, text, %{payload | "results" => results ++ Enum.map(rest, &item/1)}}
  end

  defp with_rest(error, _rest), do: error

  # Other spelling of the same values, e.g. a tag written with a #.
  defp line({:change, path, _hash, []}), do: "- #{path}: same values, written anew"

  defp line({:change, path, _hash, changes}),
    do:
      "- #{path}: " <>
        Enum.map_join(changes, "; ", fn {name, old, new} ->
          "#{name}: #{shown(old)} -> #{shown(new)}"
        end)

  defp line({:same, path, _hash}), do: "- #{path}: no change"
  defp line({:refused, path, why}), do: "- #{path}: cannot change, #{why}"

  # In full, unlike the text: what the note had is all there is to undo with.
  defp item({:change, path, _hash, changes}) do
    %{
      "path" => path,
      "before" => for({name, old, _new} <- changes, old != :none, into: %{}, do: {name, old}),
      "after" => for({name, _old, new} <- changes, new != :none, into: %{}, do: {name, new})
    }
  end

  defp item({:same, path, _hash}), do: %{"path" => path, "same" => true}
  defp item({:refused, path, why}), do: %{"path" => path, "ok" => false, "error" => why}

  defp shown(:none), do: "(none)"
  defp shown(nil), do: "(blank)"
  defp shown(value), do: FieldTable.value(value, @value_chars)
end
