defmodule EngramWeb.BodyJSONTest do
  use ExUnit.Case, async: true

  alias EngramWeb.BodyJSON

  @valid [
    ~s({"a":null,"b":[null,true,false],"c":{"d":null}}),
    ~s({"a":1,"a":2}),
    ~s({"n":[0,-1,1.5,-2.5e3,1E2,18446744073709551615]}),
    ~s({"s":"q\\" b\\\\ s\\/ n\\n t\\t u\\u0436 pair\\ud83d\\ude00","é":"ж"}),
    ~s(  {"a": 1} \r\n\t ),
    "[1, 2]",
    ~s("x"),
    "null",
    "7",
    "{}"
  ]

  @invalid [
    "",
    " ",
    "[",
    ~s({"a":),
    ~s({"a":1} x),
    ~s({"a":1}{"b":2}),
    "{'a':1}",
    "01",
    "[1,]",
    "\"a\nb\"",
    "\"\\ud83d\"",
    <<"\"", 0xFF, "\"">>,
    ~s({"a":1}) <> <<0xA0>>,
    ~s({"a":1}) <> "\u00A0"
  ]

  test "decodes to the same terms as Jason" do
    for json <- @valid, do: assert(BodyJSON.decode!(json, 100) === Jason.decode!(json), json)
  end

  test "refuses what Jason refuses" do
    for json <- @invalid do
      assert {:error, _} = Jason.decode(json)
      assert catch_error(BodyJSON.decode!(json, 100)), inspect(json)
    end
  end
end
