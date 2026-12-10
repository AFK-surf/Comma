defmodule SalixIM.Provider.LarkSuite.EmojisTest do
  use SystemsClock.Case, async: true

  alias SalixIM.Provider.LarkSuite.Emojis

  test "requests get varied receipt reactions, each stable for its message" do
    ids = for n <- 1..50, do: "om_#{n}"
    receipts = Enum.map(ids, &Emojis.receipt/1)

    assert Enum.all?(receipts, &(&1 in Emojis.receipts()))
    assert Enum.all?(receipts, &(&1 in Emojis.standard()))
    assert length(Enum.uniq(receipts)) > 1
    assert receipts == Enum.map(ids, &Emojis.receipt/1)
  end
end
