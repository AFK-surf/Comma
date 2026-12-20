defmodule SalixVerifiedKernel.TerminalTest do
  use ExUnit.Case, async: true

  alias SalixVerifiedKernel.Terminal

  test "CSI intermediate bytes stay bounded and subsequent CSI sequences still parse" do
    {term, reply} = Terminal.feed(Terminal.new(), "\e[" <> String.duplicate(" ", 1_000_000))
    assert reply == ""
    assert :erlang.external_size(term) < 65_536

    # Terminate the intermediate-bearing CSI sequence (ignored) and feed a normal CSI sequence.
    {term, _reply} = Terminal.feed(term, "m\e[2;3Hok")
    snap = Terminal.snapshot(term)
    assert Enum.at(snap["lines"], 1) == "  ok"
    assert snap["cursor"]["row"] == 2
    assert snap["cursor"]["col"] == 5
  end

  test "CPR clamps negative row offset under origin mode to 1" do
    {_term, reply} = Terminal.feed(Terminal.new(20, 10), "\e[?6h\e7\e[5;10r\e8\e[6n")
    assert reply == "\e[1;1R"
  end
end
