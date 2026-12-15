defmodule SalixIM.ProviderObservationsTest do
  use SystemsClock.Case, async: false

  alias SalixIM.ProviderObservations

  defmodule StalledPaginationS3 do
    def list(_prefix, opts) do
      token = Keyword.get(opts, :continuation_token)
      next = if is_nil(token), do: "cursor-1", else: "cursor-1"
      {:ok, %{objects: [], next: next}}
    end
  end

  setup do
    previous_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    case SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      nil -> start_supervised!(SalixStore.S3.Fake)
      _pid -> SalixStore.S3.Fake.reset()
    end

    on_exit(fn ->
      if is_nil(previous_s3) do
        SystemsRuntime.delete_env(:salix_store, :s3_backend)
      else
        SystemsRuntime.put_env(:salix_store, :s3_backend, previous_s3)
      end
    end)

    :ok
  end

  test "scan_records paginates past 500 observation records without hitting a hard scan limit" do
    connect = %{"connect_id" => "tg-paginate"}

    for index <- 1..505 do
      chat_id = "chat-#{String.pad_leading(Integer.to_string(index), 4, "0")}"

      assert :ok =
               ProviderObservations.upsert_telegram_chat(connect, %{
                 "chat_id" => chat_id,
                 "chat_type" => "group",
                 "title" => "Group #{index}"
               })
    end

    assert {:ok, chats} = ProviderObservations.list_telegram_chats("tg-paginate", "chat-0505", 10)
    assert [%{"chat_id" => "chat-0505", "title" => "Group 505"}] = chats
  end

  test "scan_records returns :invalid_pagination when S3 repeats a continuation token" do
    SystemsRuntime.put_env(:salix_store, :s3_backend, StalledPaginationS3)

    assert {:error, :invalid_pagination} =
             ProviderObservations.list_telegram_chats("tg-stalled", "", 10)
  end
end
