defmodule SalixAgent.ByteBudgetCacheTest do
  use ExUnit.Case, async: false

  alias SalixAgent.ByteBudgetCache
  alias SystemsRuntime.{ETS, PersistentTerm}

  # Interleave the second reader exactly when the first asks for a new order.
  # Only the test process has this one-shot callback.
  def draw({:unique_integer, _}, machine) do
    if callback = Process.delete(__MODULE__), do: callback.()
    machine.()
  end

  def draw(_, machine), do: machine.()

  test "two readers of one order leave exactly one index entry" do
    :ok = ByteBudgetCache.create(__MODULE__)
    key = {:_, :"$1"}
    :ok = ByteBudgetCache.put(__MODULE__, key, :value, 1, 4)
    world = {SystemsRuntime.Proc, :world}
    previous = PersistentTerm.get(world, nil)

    Process.put(__MODULE__, fn ->
      task = SystemsRuntime.Task.async(fn -> ByteBudgetCache.lookup(__MODULE__, key) end)
      assert {:ok, :value} = SystemsRuntime.Task.await(task, :infinity)
    end)

    try do
      PersistentTerm.put(world, __MODULE__)
      assert {:ok, :value} = ByteBudgetCache.lookup(__MODULE__, key)
    after
      if previous, do: PersistentTerm.put(world, previous), else: PersistentTerm.erase(world)
    end

    assert Process.get(__MODULE__) == nil
    assert ETS.info(__MODULE__.Order, :size) == 1

    for i <- 1..4, do: ByteBudgetCache.put(__MODULE__, i, i, 1, 4)
    assert :miss = ByteBudgetCache.lookup(__MODULE__, key)
    assert ETS.info(__MODULE__.Order, :size) == 4
  end
end
