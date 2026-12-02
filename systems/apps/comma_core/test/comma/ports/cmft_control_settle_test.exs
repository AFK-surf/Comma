defmodule Comma.Ports.CmftControlSettleTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias Comma.Ports.CmftControl.Cache

  setup do
    SalixStore.RepoTestSetup.ensure!()
    Cache.reset_all()
    on_exit(fn -> Cache.reset_all() end)
    :ok
  end

  test "default Salix settle scope waits for an in-flight CmftControl cache refresh before moving the clock" do
    t0 = SystemsClock.monotonic_time(:millisecond)
    timer_ref = SystemsClock.send_after(self(), :early_jump, 100)

    fetch_fn = fn ->
      # Real Postgrex wait inside Comma.TaskSupervisor, matching a BFT lookup.
      SalixStore.Repo.query!("SELECT pg_sleep(0.05)")
      {:ok, MapSet.new(["grp1_refreshed"])}
    end

    waiter =
      Task.async(fn ->
        Cache.ensure_fresh(fetch_fn, 5_000, 300)
      end)

    result = settled_await(waiter)

    assert {:ok, groups} = result
    assert MapSet.member?(groups, "grp1_refreshed")
    assert SystemsClock.monotonic_time(:millisecond) == t0
    refute_received :early_jump
    _ = SystemsClock.cancel_timer(timer_ref)
  end
end
