defmodule Engram.KeywordStore.Tantivy.DigestTest do
  # The reconcile checksum is computed twice: by Postgres over chunk rows
  # and by kwsearch over its docs (`point_digest` in native/kwsearch). The
  # three implementations (Elixir, SQL, Rust) must agree bit for bit.
  use Engram.DataCase, async: true

  import Ecto.Query
  import Engram.KeywordStore.Tantivy.Digest, only: [point_sql: 1]

  alias Engram.KeywordStore.Tantivy.Digest

  test "a point's digest is its id's 64-bit halves XORed (golden, same as kwsearch's test)" do
    # Rust: point_digest(&Uuid::from_u64_pair(6, 3)) == 5.
    assert Digest.point("00000000-0000-0006-0000-000000000003") == 5
    assert Digest.point("ffffffff-ffff-ffff-0000-000000000000") == 0xFFFF_FFFF_FFFF_FFFF
  end

  test "a set's digest is the wrapping sum, order-independent" do
    ids = for _ <- 1..50, do: Ecto.UUID.generate()
    assert Digest.sum(ids) == Digest.sum(Enum.reverse(ids))
    assert Digest.sum([]) == 0

    big = "ffffffff-ffff-ffff-0000-000000000000"
    assert Digest.sum([big, big]) == 0xFFFF_FFFF_FFFF_FFFE, "wraps at 2^64"
  end

  test "the SQL sum equals the Elixir one, wrap and sign included" do
    ids =
      ["ffffffff-ffff-ffff-0000-000000000000", "80000000-0000-0000-0000-000000000001"] ++
        for(_ <- 1..200, do: Ecto.UUID.generate())

    rows = Enum.map(ids, &%{id: &1})

    sql_sum =
      from(v in values(rows, %{id: Ecto.UUID}), select: sum(point_sql(v.id)))
      |> Repo.one()
      |> Digest.from_db()

    assert sql_sum == Digest.sum(ids)
    assert Digest.from_db(nil) == 0
  end
end
