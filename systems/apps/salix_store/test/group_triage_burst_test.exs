defmodule SalixStore.GroupTriageBurstTest do
  use ExUnit.Case, async: false

  alias SalixStore.{GroupTriageBurst, Ids}

  setup do
    previous = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, previous),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)
    end)

    {:ok, group: Ids.new_group_id(Ids.new_tenant_id())}
  end

  defp take(group, id, now, opts \\ []) do
    {:ok, place} =
      GroupTriageBurst.take(group, id, [now_ms: now, limit: 2, window_ms: 1_000] ++ opts)

    {place.verdict, place.waited}
  end

  test "a window admits the limit; a batch waits once, then is shed", %{
    group: group
  } do
    assert take(group, "a", 0) == {:admitted, false}
    assert take(group, "b", 1) == {:admitted, false}
    assert take(group, "c", 2) == {:deferred, false}
    assert take(group, "d", 3) == {:deferred, false}

    # The next window: one that waited gets its place, whoever fills the rest.
    assert take(group, "c", 1_000) == {:admitted, true}
    assert take(group, "e", 1_001) == {:admitted, false}

    # No place again: shed.
    assert take(group, "d", 1_002) == {:shed, true}
    assert :ok = GroupTriageBurst.forget(group, "d")
    assert take(group, "d", 1_004) == {:deferred, false}

    assert {:ok, %{limit: 2, window_seconds: 1}} =
             GroupTriageBurst.take(group, "f", now_ms: 1_005, limit: 2, window_ms: 1_000)
  end

  test "a shed batch stays shed with places free, and knows whether that was told", %{
    group: group
  } do
    full = [now_ms: 0, limit: 0]
    assert {:ok, %{verdict: :deferred}} = GroupTriageBurst.take(group, "a", full)
    assert {:ok, %{verdict: :shed, told: false}} = GroupTriageBurst.take(group, "a", full)

    free = [now_ms: 120_000, limit: 5]
    assert {:ok, %{verdict: :shed, told: false}} = GroupTriageBurst.take(group, "a", free)
    assert :ok = GroupTriageBurst.told(group, "a")
    assert {:ok, %{verdict: :shed, told: true}} = GroupTriageBurst.take(group, "a", free)

    # It took none of the places.
    for id <- ~w(b c d e f),
        do: assert({:ok, %{verdict: :admitted}} = GroupTriageBurst.take(group, id, free))
  end

  test "a batch gets two places at most, a wait between them or not", %{group: group} do
    assert take(group, "a", 0) == {:admitted, false}
    assert take(group, "b", 1) == {:admitted, false}
    assert take(group, "a", 2) == {:deferred, false}
    assert take(group, "a", 1_000) == {:admitted, true}
    assert take(group, "a", 1_001) == {:spent, true}
    assert take(group, "a", 5_000) == {:spent, true}

    # A spent batch takes no place.
    assert take(group, "c", 5_001) == {:admitted, false}
    assert take(group, "d", 5_002) == {:admitted, false}
  end

  test "a take that read its clock before the current window opened counts in that window", %{
    group: group
  } do
    assert take(group, "a", 5_000) == {:admitted, false}

    # Written late, by a node that read the time first.
    assert take(group, "b", 3_500) == {:admitted, false}
    assert take(group, "c", 3_600) == {:deferred, false}

    # The window did not go back: at its own time it is still full.
    assert take(group, "d", 5_001) == {:deferred, false}
    assert take(group, "e", 5_999) == {:deferred, false}
    assert take(group, "e", 6_000) == {:admitted, true}
  end

  test "takes at once admit the limit and no more", %{group: group} do
    verdicts =
      1..6
      |> Enum.map(fn n ->
        SystemsRuntime.Task.async(fn -> take(group, "b#{n}", 1_000 - n) end)
      end)
      |> Enum.map(&SystemsRuntime.Task.await(&1, :infinity))

    assert Enum.frequencies(verdicts) == %{{:admitted, false} => 2, {:deferred, false} => 4}
  end

  test "only so many batches wait; one more is shed at once", %{group: group} do
    for {id, n} <- Enum.with_index(~w(a b)), do: take(group, id, n)
    assert take(group, "c", 2, max_waiting: 1) == {:deferred, false}
    assert take(group, "d", 3, max_waiting: 1) == {:shed, false}
  end

  test "each Group has its own limit", %{group: group} do
    for {id, n} <- Enum.with_index(~w(a b)), do: take(group, id, n)
    assert take(group, "c", 3) == {:deferred, false}
    assert take(Ids.new_group_id(Ids.new_tenant_id()), "c", 3) == {:admitted, false}
  end
end
