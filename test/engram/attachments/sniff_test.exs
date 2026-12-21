defmodule Engram.Attachments.SniffTest do
  @moduledoc """
  Golden vectors for the pulled-file sniff (spec 2026-12-18 section 8.3):
  executables are refused by their bytes whatever the name, text means
  UTF-8 without NUL, and a contradicting signature wins over the extension.
  """
  use ExUnit.Case, async: true

  import Engram.Test.RandomText

  alias Engram.Attachments.Sniff

  @executables %{
    "PE" => "MZ" <> <<0x90, 0, 3, 0>>,
    "ELF" => <<0x7F, "ELF", 2, 1, 1>>,
    "Mach-O 32 BE" => <<0xFE, 0xED, 0xFA, 0xCE, 0>>,
    "Mach-O 64 BE" => <<0xFE, 0xED, 0xFA, 0xCF, 0>>,
    "Mach-O 32 LE" => <<0xCE, 0xFA, 0xED, 0xFE, 0>>,
    "Mach-O 64 LE" => <<0xCF, 0xFA, 0xED, 0xFE, 0>>,
    "Mach-O fat" => <<0xCA, 0xFE, 0xBA, 0xBE, 0>>,
    "Mach-O fat LE" => <<0xBE, 0xBA, 0xFE, 0xCA, 0>>,
    "shebang" => "#!/bin/sh\nrm -rf ~\n",
    "BOM shebang" => <<0xEF, 0xBB, 0xBF>> <> "#!/usr/bin/env python\n"
  }

  test "every executable magic is refused" do
    for {name, head} <- @executables do
      assert Sniff.executable?(head), "#{name} passed"
    end
  end

  test "documents and media are not executables" do
    for head <- ["%PDF-1.7\n", <<0x89, "PNG\r\n", 0x1A, "\n">>, "hello world", "", "M", "#"] do
      refute Sniff.executable?(head), inspect(head)
    end
  end

  # #3119: bare base64 starts with "MZ" once in 4,096 draws, so a random test
  # body was refused as a Windows executable at random.
  test "a random_text body never reads as an executable or a known type" do
    raw = Base.decode64!("MZ" <> String.duplicate("A", 98))
    body = random_text(100, raw)

    assert Sniff.executable?(Base.encode64(raw))
    refute Sniff.executable?(body)
    assert Sniff.mime(body) == nil
    assert byte_size(body) == 100
    assert Enum.map([0, 1, 5, 6], &byte_size(random_text(&1))) == [0, 1, 5, 6]
  end

  test "text is valid UTF-8 without NUL" do
    assert Sniff.text?("plain ascii\n")
    assert Sniff.text?("héllo wörld ✓")
    assert Sniff.text?("")
    refute Sniff.text?("abc" <> <<0>> <> "def")
    refute Sniff.text?(<<0xFF, 0xFE, 0xFD>>)
    refute Sniff.text?(<<0x89, "PNG\r\n", 0x1A, "\n">>)
  end

  test "a code point cut by the end of the head is still text, but not mid-file" do
    cut = String.duplicate("a", Sniff.head_bytes() - 1) <> <<0xE2>>
    assert Sniff.text?(cut)
    refute Sniff.text?("short" <> <<0xE2>>)
  end

  test "signatures name their type" do
    assert Sniff.mime(<<0x89, "PNG\r\n", 0x1A, "\n", 0>>) == "image/png"
    assert Sniff.mime(<<0xFF, 0xD8, 0xFF, 0xE0>>) == "image/jpeg"
    assert Sniff.mime("%PDF-1.4") == "application/pdf"
    assert Sniff.mime(<<0, 0, 0, 0x18, "ftypmp42">>) == "video/mp4"
    assert Sniff.mime("just words") == nil
  end

  describe "effective_mime/2" do
    test "PNG bytes under .txt are stored as an image" do
      assert Sniff.effective_mime(<<0x89, "PNG\r\n", 0x1A, "\n", 0>>, "text/plain") == "image/png"
    end

    test "an MP4 named .txt is a video, not text" do
      assert Sniff.effective_mime(<<0, 0, 0, 0x18, "ftypisom">>, "text/plain") == "video/mp4"
    end

    test "binary bytes claiming a text extension are not text" do
      assert Sniff.effective_mime(<<1, 2, 0, 3>>, "text/plain") == "application/octet-stream"
    end

    test "UTF-8 text under .md keeps its type" do
      assert Sniff.effective_mime("# notes\n", "text/markdown") == "text/markdown"
    end

    test "an agreeing signature keeps the extension's type" do
      assert Sniff.effective_mime(<<0, 0, 0, 0x18, "ftypM4A ">>, "audio/mp4") == "audio/mp4"

      assert Sniff.effective_mime(
               "PK" <> <<3, 4>>,
               "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
             ) == "application/vnd.openxmlformats-officedocument.wordprocessingml.document"

      assert Sniff.effective_mime(<<0xFF, 0xD8, 0xFF, 0xE0>>, "image/jpeg") == "image/jpeg"
    end

    test "a PDF named .png is stored as a PDF" do
      assert Sniff.effective_mime("%PDF-1.7", "image/png") == "application/pdf"
    end
  end
end
