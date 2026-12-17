defmodule Minga.Extension.InstallOutputLinesTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.InstallOutputLines, as: Lines

  test "splits finished lines from the unfinished rest and drops the \\r that ends a line" do
    assert Lines.split("a\r\nb\nc") == {["a", "b"], "c"}
    assert Lines.split("a\n") == {["a"], ""}
    assert Lines.split("") == {[], ""}
  end

  test "a tab reaches the next multiple of 8 columns, counting each character as one" do
    assert Lines.clean("ab\tc") == "ab      c"
    assert Lines.clean("\tc") == "        c"
    assert Lines.clean("λλλλλλλλ\tc") == "λλλλλλλλ        c"
  end

  test "removes ANSI sequences, other controls, a stray \\r and DEL" do
    assert Lines.clean("\e[1;31mred\e[0m") == "red"
    assert Lines.clean("\e]0;title\abody") == "body"
    assert Lines.clean("\e]8;;http://x\e\\link") == "link"
    assert Lines.clean("a\rb\a\x7Fc\x01") == "abc"
    # Any other ESC sequence is two bytes, ESC and the byte after it.
    assert Lines.clean("\e=plain") == "plain"
  end

  test "keeps bytes that are not valid UTF-8" do
    assert Lines.clean(<<"a", 0xFF, "b">>) == <<"a", 0xFF, "b">>
  end

  test "cuts a line longer than 4,096 bytes at a character boundary" do
    line = String.duplicate("λ", 2049)
    cut = Lines.clean(line)
    assert byte_size(cut) == 4096
    assert String.valid?(cut)

    odd = "a" <> String.duplicate("λ", 2048)
    assert byte_size(Lines.clean(odd)) == 4095
  end
end
