defmodule Mix.Tasks.Engram.ReverifyAttachmentsTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Engram.ReverifyAttachments

  describe "target/1" do
    test "--attachment alone" do
      assert ReverifyAttachments.target(attachment: "a1") == {:attachment, "a1"}
    end

    # OptionParser keeps flag order, so `--force --attachment ID` puts
    # `:force` first; matching on the list head fell through to `:user`
    # and raised KeyError.
    test "--force before --attachment" do
      assert ReverifyAttachments.target(force: true, attachment: "a1") == {:attachment, "a1"}
    end

    test "--user" do
      assert ReverifyAttachments.target(user: "u1", force: true) == {:user, "u1"}
    end
  end
end
