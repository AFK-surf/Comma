defmodule Comma.AuthChallengeStore.MemoryTest do
  use SystemsClock.Case, async: false

  alias Comma.AuthChallengeStore.Memory

  test "ETS table is owned by the supervised Memory server and survives caller exit" do
    owner = SystemsRuntime.Server.whereis(Memory)
    assert is_pid(owner)
    assert SystemsRuntime.ETS.info(Memory, :owner) == owner

    task = SystemsRuntime.Task.async(fn -> Memory.reset!() end)
    assert true = SystemsRuntime.Task.await(task, :infinity)

    assert SystemsRuntime.ETS.whereis(Memory) != :undefined
    assert SystemsRuntime.ETS.info(Memory, :owner) == owner
    assert true = Memory.reset!()
  end
end
