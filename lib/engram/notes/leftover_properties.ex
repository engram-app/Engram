defmodule Engram.Notes.LeftoverProperties do
  @moduledoc """
  Counts property values that are stored in a note's CRDT doc but missing from
  its key order, so the note's text does not show them. Done by the full body
  audit (`Engram.Notes.BodyDriftAudit`), which walks every live note anyway.

  Lost properties (Engram#3139) leave this shape: the server, the plugin and
  the web app took the key order from a `key:` line regex that skipped some
  names, stored the value, and wrote the note back without the property. But a
  leftover alone does not prove a loss. A user who removed a property on
  purpose leaves one too, when

    * a delete or a rename on one device raced an edit of the value on another;
    * the web app's Remove button took a property kept as raw text (it left the
      raw span behind).

  So the buckets are named for what is known, the NAME and where the value is:

    * `reserved_name`: the canonical form of the name does not match the old
      regex (`'yes': 1`, `'2024': x`). Lost, or one of the races above. That
      form is today's writer's, so it includes names the older writer left bare
      and a reader then took for something else (`... x`, `.5`; Engram#3165).
    * `other`: an ordinary name. A race, or a source line whose shape the regex
      skipped (`k : 1`, an indented or flow block, a quoted `"title"`).
    * `raw_text`: only the raw span is left, whatever the name.

  Each value is counted in one place. One that the stored body shows and the
  CRDT text does not is in the audit's `properties_only_in_body`
  (`Engram.Notes.DriftReason.only_in_body/2`), at risk with the next save, and
  not a leftover here. When a side's properties cannot be read whole, or only an
  edit not yet checkpointed hides the value, the stored body may still show a
  value counted here.

  Counted only while the `body_audit_leftovers` flag is on.

  The counts can also be too low: a later save, a rebuild or a compaction
  erases leftovers, and a fence lifted out of the body never left one. So they
  bound nothing; they say where to look. `any` is every note with a leftover,
  so totals never count a note, vault or customer twice. Notes in the trash are
  not counted: the user deleted those.

  Counts only. No key name or value leaves this module; the customers and
  vaults seen are kept as short HMACs, for the distinct counts.
  """
  alias Engram.Crypto.HMAC
  alias Engram.Notes.{CrdtBridge, Frontmatter}

  @kinds ~w(reserved_name other raw_text)a
  @buckets Enum.map(@kinds, &to_string/1) ++ ["any"]
  @fields ~w(notes properties users vaults)
  @seen ~w(users vaults)
  # Bounded by the literals above.
  @measurements for(b <- @buckets, f <- @fields, do: :"leftover_#{b}_#{f}") ++
                  [:leftover_unreadable]
  # What the server (and both clients) took a block's keys from, before #3139.
  @old_key_line ~r/^([^\s:][^:]*):/

  @type found :: %{
          reserved_name: non_neg_integer(),
          other: non_neg_integer(),
          raw_text: non_neg_integer()
        }
  @typedoc "JSON-shaped: it is stored between the audit's hops."
  @type tally :: %{String.t() => map() | non_neg_integer()}

  @doc """
  The leftovers in one note's doc (its state with the tail applied), less the
  names in `counted`, which the audit counts itself.
  """
  @spec find(Yex.Doc.t(), [String.t()]) :: found()
  def find(%Yex.Doc{} = doc, counted \\ []) do
    {order, values} = CrdtBridge.frontmatter_of(doc)
    order = order ++ counted
    left = Map.keys(values) -- order
    raw = (Map.keys(CrdtBridge.raw_frontmatter_of(doc)) -- order) -- left
    {other, reserved} = Enum.split_with(left, &old_regex_reads?/1)
    %{reserved_name: length(reserved), other: length(other), raw_text: length(raw)}
  end

  defp old_regex_reads?(key),
    do: match?([_, ^key], Regex.run(@old_key_line, Frontmatter.emit([key], %{key => "1"})))

  @spec new() :: tally()
  def new do
    empty = %{"notes" => 0, "properties" => 0, "users" => %{}, "vaults" => %{}}
    @buckets |> Map.new(&{&1, empty}) |> Map.put("unreadable", 0)
  end

  @doc "`tally` with one note's result."
  @spec add(tally(), found() | :unreadable, Ecto.UUID.t(), Ecto.UUID.t()) :: tally()
  def add(tally, :unreadable, _user_id, _vault_id),
    do: Map.update!(tally, "unreadable", &(&1 + 1))

  def add(tally, found, user_id, vault_id) do
    counts = Enum.map(@kinds, &{to_string(&1), Map.fetch!(found, &1)})
    any = counts |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    for {bucket, n} <- [{"any", any} | counts],
        n > 0,
        reduce: tally do
      tally ->
        Map.update!(tally, bucket, fn b ->
          %{
            "notes" => b["notes"] + 1,
            "properties" => b["properties"] + n,
            "users" => Map.put(b["users"], short(user_id), 1),
            "vaults" => Map.put(b["vaults"], short(vault_id), 1)
          }
        end)
    end
  end

  # 64 bits: no collision worth counting at any size this can reach.
  defp short(id), do: id |> HMAC.hash_id() |> binary_part(0, 16)

  @doc "The keys of `counts/1`, for metrics and logs."
  # No @spec: dialyzer's :underspecs flags `[atom()]` against the literal list.
  def measurements, do: @measurements

  @doc "The totals of a tally."
  @spec counts(tally()) :: keyword(non_neg_integer())
  def counts(tally) do
    totals = for bucket <- @buckets, field <- @fields, do: total(field, tally[bucket][field])
    Enum.zip(@measurements, totals ++ [tally["unreadable"]])
  end

  defp total(field, seen) when field in @seen, do: map_size(seen)
  defp total(_field, n), do: n
end
