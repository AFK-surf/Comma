defmodule SalixStore.GroupTriageBotLimitTest do
  use ExUnit.Case, async: false

  alias SalixStore.{GroupTriageBotLimit, Ids}

  setup do
    previous = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, previous),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)
    end)

    group = Ids.new_group_id(Ids.new_tenant_id())
    {:ok, chat: %{group_id: group, connect_id: "con_1", chat_id: "oc_1"}}
  end

  defp take(chat, id, now) do
    {:ok, verdict} =
      GroupTriageBotLimit.take(chat, id, now_ms: now, limit: 2, window_ms: 1_000)

    verdict
  end

  test "with one place left, two batches at once take one", %{chat: chat} do
    assert take(chat, "a", 0) == :admitted

    verdicts =
      ~w(b c)
      |> Enum.map(fn id -> SystemsRuntime.Task.async(fn -> take(chat, id, 1) end) end)
      |> Enum.map(&SystemsRuntime.Task.await(&1, :infinity))

    assert Enum.sort(verdicts) == [:admitted, :full]
  end

  test "the window slides; a batch claimed again keeps its place; one given back is free", %{
    chat: chat
  } do
    assert take(chat, "a", 0) == :admitted
    assert take(chat, "b", 600) == :admitted
    assert take(chat, "b", 700) == :admitted
    assert take(chat, "c", 999) == :full
    assert take(chat, "c", 1_000) == :admitted
    assert take(chat, "a", 1_001) == :full

    assert :ok = GroupTriageBotLimit.release(chat, "a")
    assert take(chat, "d", 1_002) == :full
    assert :ok = GroupTriageBotLimit.release(chat, "c")
    assert take(chat, "d", 1_003) == :admitted

    assert take(%{chat | chat_id: "oc_2"}, "e", 1_003) == :admitted
  end
end
