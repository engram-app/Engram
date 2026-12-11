defmodule Engram.KeywordStore.Tantivy.Digest do
  @moduledoc """
  The keyword reconcile's checksum of a point set, the same on both sides
  without decrypting any text: a point's share is its id's two 64-bit
  halves (big-endian) XORed, and a set's digest is the wrapping sum of
  those mod 2^64 (order-independent). kwsearch computes it over its live
  docs (`point_digest` in native/kwsearch, `/notes` and `/digest`), the app
  over its chunk rows (`point_sql/1`). Embedded point ids are
  content-derived (v5 of the chunk fingerprint, `Engram.Indexing`), so a
  changed chunk changes the digest even at an equal chunk count. Floor
  (keyword-only) points are NOT: their id is `v5(note, "", ordinal)`, so an
  edit to a floor note at an equal count keeps its digest and a lost feed
  row for it goes unrepaired (Engram#2933, fixed with the P3 re-chunk).

  `DigestTest` pins the three forms (Elixir, SQL, Rust) to one golden value.
  """

  import Bitwise

  @mod 1 <<< 64

  @doc "A point id's share: its high and low 64 bits XORed."
  @spec point(String.t() | <<_::128>>) :: non_neg_integer()
  def point(<<hi::64, lo::64>>), do: bxor(hi, lo)
  def point(id) when is_binary(id), do: id |> Ecto.UUID.dump!() |> point()

  @doc "A set of point ids' digest: the wrapping sum of `point/1`."
  @spec sum([String.t()]) :: non_neg_integer()
  def sum(ids), do: Enum.reduce(ids, 0, &rem(&2 + point(&1), @mod))

  @doc """
  A SQL `sum(point_sql(...))` (numeric, signed bigint shares, NULL over no
  rows) as the u64 digest.
  """
  @spec from_db(Decimal.t() | integer() | nil) :: non_neg_integer()
  def from_db(nil), do: 0
  def from_db(%Decimal{} = d), do: d |> Decimal.to_integer() |> from_db()
  def from_db(n) when is_integer(n), do: Integer.mod(n, @mod)

  @doc """
  A point id column's share in SQL (a signed bigint, the same 64 bits as
  `point/1`); sum it and read the sum through `from_db/1`.
  """
  defmacro point_sql(id) do
    quote do
      fragment(
        "((('x' || encode(substring(uuid_send(?) from 1 for 8), 'hex'))::bit(64)::bigint) # (('x' || encode(substring(uuid_send(?) from 9 for 8), 'hex'))::bit(64)::bigint))",
        unquote(id),
        unquote(id)
      )
    end
  end
end
