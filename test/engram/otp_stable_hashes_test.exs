defmodule Engram.OtpStableHashesTest do
  # Values computed on OTP 27.3.4.14 (the release before the OTP 29 move).
  # Each is stored or shared across nodes, so an OTP upgrade that moved one
  # would split a mixed fleet:
  #   * `notes.payload_hash` (`Indexing.identity_hash/1`, sha256 of
  #     `term_to_binary(map, [:deterministic])`, which OTP does not promise
  #     to keep across releases): a move rewrites every Qdrant payload;
  #   * `notes.key_alias_version` (`KeyAliases`, sha256 of `term_to_binary`
  #     of the sorted alias list): a move re-heals every note;
  #   * `pg_advisory_xact_lock` keys and the CRDT index room's client id
  #     (`:erlang.phash2/2`): a move lets two nodes hold "one" lock.
  use ExUnit.Case, async: true

  @u "0b6f5c1e-3c2a-4d8e-9f10-112233445566"
  @v "7d9e8f70-1a2b-4c3d-8e4f-a0b1c2d3e4f5"
  @n "c0ffee00-dead-4bee-8f00-0123456789ab"

  test "the payload identity hash" do
    hash = Engram.Indexing.identity_hash(%{user_id: @u, vault_id: @v, id: @n})

    assert Base.encode16(hash, case: :lower) ==
             "c5faa1746861701656d7cf85a8fcd8f2d5ef79ab06363afcb892de1bc74a1111"
  end

  test "the external term format of an alias table" do
    aliases =
      Enum.sort([
        {"種類", {"type", 0}},
        {"beschreibung", {"description", 3}},
        {"état", {"status", 12}}
      ])

    assert Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(aliases)), case: :lower) ==
             "4c698cb5b2c6be61be1da66a471ff668a276055c7c19ef7551895df431485828"
  end

  test "phash2 lock keys and client ids" do
    assert :erlang.phash2({@u, :crypto.hash(:sha256, "path")}, 2_147_483_647) == 1_146_602_596
    assert :erlang.phash2({@u, :dek_rotation}, 2_147_483_647) == 1_073_091_569
    assert :erlang.phash2({:crdt_index_server, @v}, 4_294_967_296) == 1_395_097_899
  end

  # Self-host password hashes (`users.password_hash`) were written by
  # bcrypt_elixir 3.x on OTP 27 and must still verify on this NIF build.
  # Both literals were checked with libxcrypt's crypt(3), not bcrypt_elixir:
  # the OpenBSD test vector ($2a$, cost 5) and a $2b$ cost-12 hash, the
  # prefix and cost Accounts stores in prod.
  test "stored bcrypt hashes still verify" do
    vector = "$2a$05$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW"
    assert Bcrypt.verify_pass("U*U", vector)

    h = "$2b$12$abcdefghijklmnopqrstuuSzeGHjqkyXMcwv7qs/m44RtKBidopDK"
    assert Bcrypt.verify_pass("longpassword1", h)
    refute Bcrypt.verify_pass("longpassword2", h)
  end
end
