defmodule Engram.YjsMergeGolden do
  @moduledoc """
  Fixed-input Yjs merge scenarios for the byte-golden in
  `test/engram/native/yjs_merge_golden_test.exs`. Every client id is pinned, so
  the encoded update is a pure function of the yrs build. The committed
  `test/support/fixtures/yjs_merge_golden.json` was generated on x86; the arm64
  CI job (`arm64-exunit`) must reproduce it byte for byte.

  Regenerate (x86, only when the yrs/y_ex dependency changes the encoding on
  purpose): `MIX_ENV=test mix run test/support/fixtures/yjs_merge_golden.gen.exs`
  """
  alias Yex.{Doc, Text}

  @root "content"

  defp doc(client_id),
    do: Doc.with_options(%Doc.Options{client_id: client_id, offset_kind: :utf16})

  defp text(doc), do: Doc.get_text(doc, @root)

  defp state(doc) do
    {:ok, update} = Yex.encode_state_as_update(doc)
    update
  end

  defp seeded(client_id, body) do
    d = doc(client_id)
    Text.insert(text(d), 0, body)
    d
  end

  defp fork(client_id, base) do
    d = doc(client_id)
    :ok = Yex.apply_update(d, state(base))
    d
  end

  defp merge(into, from), do: :ok = Yex.apply_update(into, state(from))

  # name => {merged docs in two orders}, built from pinned client ids.
  defp scenarios do
    [
      {"concurrent_insert_same_index",
       fn ->
         base = seeded(100, "hello world")
         a = fork(1, base)
         b = fork(2, base)
         Text.insert(text(a), 5, "X")
         Text.insert(text(b), 5, "Y")
         Text.delete(text(b), 0, 1)
         {a, b}
       end},
      {"multibyte_utf16",
       fn ->
         base = seeded(100, "café \u{1F600} note\n")
         a = fork(3, base)
         b = fork(4, base)
         Text.insert(text(a), 5, "\u{1F680}")
         Text.delete(text(b), 0, 4)
         Text.insert(text(b), 0, "日本語")
         {a, b}
       end},
      {"cleared_and_retyped",
       fn ->
         base = seeded(100, "old text")
         a = fork(5, base)
         Text.delete(text(a), 0, 8)
         Text.insert(text(a), 0, "new text")
         b = fork(6, base)
         Text.insert(text(b), 8, " tail")
         {a, b}
       end}
    ]
  end

  @doc "name => %{update_b64, text, order_independent} for every scenario."
  def build do
    for {name, make} <- scenarios(), into: %{} do
      {a, b} = make.()
      {a2, b2} = make.()
      merge(a, b)
      merge(b2, a2)
      update = state(a)

      {name,
       %{
         "update_b64" => Base.encode64(update),
         "text" => Text.to_string(text(a)),
         "order_independent" =>
           update == state(b2) and Text.to_string(text(a)) == Text.to_string(text(b2))
       }}
    end
  end
end
