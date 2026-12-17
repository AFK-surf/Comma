defmodule SalixIM.TestSupport.BanditServerTest do
  use SystemsClock.Case, async: true

  alias SalixIM.TestSupport.BanditServer

  test "Mix partitions cover the TCP range in order without overlap" do
    ranges = for id <- 1..20, do: BanditServer.port_range(Integer.to_string(id))
    assert Enum.all?(ranges, &(Range.size(&1) == 1_000))
    assert Enum.flat_map(ranges, & &1) == Enum.to_list(20_000..39_999)
  end

  test "standalone and unsupported partitions retain the full TCP range" do
    for partition <- [nil, "", "0", "-1", "2x", "21"] do
      assert BanditServer.port_range(partition) == 20_000..39_999
    end
  end

  test "the counter consumes the last port once and never enters the next partition" do
    key = {__MODULE__, :next_port}
    on_exit(fn -> SystemsRuntime.PersistentTerm.erase(key) end)

    assert BanditServer.next_port!(key, 20_998..20_999) == 20_998
    assert BanditServer.next_port!(key, 20_998..20_999) == 20_999

    assert_raise RuntimeError, "test Bandit port range 20998..20999 exhausted", fn ->
      BanditServer.next_port!(key, 20_998..20_999)
    end
  end
end
