defmodule SalixVerifiedKernel.TerminalTest do
  use SystemsClock.Case, async: true
  use ExUnitProperties

  alias SalixVerifiedKernel.Terminal

  defp screen(bytes, cols \\ 20, rows \\ 5) do
    {term, _replies} = Terminal.feed(Terminal.new(cols, rows), IO.iodata_to_binary(bytes))
    Terminal.snapshot(term)
  end

  defp lines(bytes, cols \\ 20, rows \\ 5), do: screen(bytes, cols, rows)["lines"]

  test "shell output wraps at the right edge and scrolls at the bottom" do
    snapshot =
      screen(["$ echo 1234567890123456789012345\r\n", "1234567890123456789012345\r\n", "$ "])

    assert snapshot["lines"] == [
             "$ echo 1234567890123",
             "456789012345",
             "12345678901234567890",
             "12345",
             "$"
           ]

    assert snapshot["cursor"] == %{"row" => 5, "col" => 3, "visible" => true}

    # Two more lines push the oldest rows off the top.
    assert lines(["a\r\nb\r\nc\r\nd\r\ne\r\nf\r\ng"]) == ["c", "d", "e", "f", "g"]
  end

  test "a full-screen program's alternate screen restores the shell screen on exit" do
    bytes = [
      "$ vim notes\r\n",
      "\e[?1049h\e[H\e[2J~ editing\e[5;1H-- INSERT --",
      "\e[?1049l"
    ]

    during = screen(Enum.take(bytes, 2))
    assert during["alternate_screen"]
    assert hd(during["lines"]) == "~ editing"

    after_exit = screen(bytes)
    refute after_exit["alternate_screen"]
    assert after_exit["lines"] == ["$ vim notes", "", "", "", ""]
    assert after_exit["cursor"] == %{"row" => 2, "col" => 1, "visible" => true}
  end

  test "resize clamps bounds, keeps top-left, and scrolls top rows off when cursor falls below new last row" do
    {term, ""} = Terminal.feed(Terminal.new(20, 5), "r1\r\nr2\r\nr3\r\nr4\r\nr5")
    resized = Terminal.resize(term, 10, 3)
    snap = Terminal.snapshot(resized)

    assert snap["cols"] == 10
    assert snap["rows"] == 3
    assert snap["lines"] == ["r3", "r4", "r5"]
    assert snap["cursor"] == %{"row" => 3, "col" => 3, "visible" => true}

    clamped = Terminal.new(1, 1) |> Terminal.snapshot()
    assert clamped["cols"] == 10
    assert clamped["rows"] == 2
  end

  test "DSR/DA queries emit replies and DECCKM toggles application_cursor?" do
    term = Terminal.new(20, 5)
    refute Terminal.application_cursor?(term)

    {term, replies} = Terminal.feed(term, "\e[?1h\e[3;5H\e[6n\e[5n\e[c")
    assert Terminal.application_cursor?(term)
    assert replies == "\e[3;5R\e[0n\e[?1;2c"

    {term, ""} = Terminal.feed(term, "\e[?1l")
    refute Terminal.application_cursor?(term)
  end

  test "OSC title, SGR colors, scroll regions, and out-of-bounds cursor clamp cleanly" do
    snap =
      screen([
        "\e]2;my shell\a",
        "\e[31mred\e[0m",
        "\e[999;999H",
        "X"
      ])

    assert snap["title"] == "my shell"
    assert Enum.at(snap["lines"], 0) == "red"
    assert Enum.at(snap["lines"], 4) == String.duplicate(" ", 19) <> "X"
    assert snap["cursor"] == %{"row" => 5, "col" => 20, "visible" => true}
  end

  test "handles malformed escape sequences, CAN abort, empty input, and split or invalid UTF-8" do
    term = Terminal.new(20, 4)
    {term, ""} = Terminal.feed(term, "")

    # Split 3-byte UTF-8 wide char across feed calls + combining mark
    <<b1::binary-size(1), b2::binary-size(2)>> = "中"
    {term, ""} = Terminal.feed(term, b1)
    {term, ""} = Terminal.feed(term, b2 <> "e\u0301")

    # Malformed CSI aborted by CAN (0x18), followed by invalid UTF-8 bytes
    {term, ""} = Terminal.feed(term, "\e[12;34\x18ok" <> <<0xFF, 0xC3, ?a>>)

    snap = Terminal.snapshot(term)
    assert hd(snap["lines"]) == "中e\u0301ok\uFFFD\uFFFDa"
    assert Enum.drop(snap["lines"], 1) == ["", "", ""]
  end
end
