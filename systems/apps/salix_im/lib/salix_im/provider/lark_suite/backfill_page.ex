defmodule SalixIM.Provider.LarkSuite.BackfillPage do
  @moduledoc false

  def chat_containers(data) do
    for %{"chat_id" => chat_id} when is_binary(chat_id) and chat_id != "" <-
          List.wrap(data["items"]) do
      %{"container_type" => "chat", "container_id" => chat_id, "chat_id" => chat_id}
    end
  end

  def cursor(container) do
    token = blank_nil(container["page_token"])

    # The API accepts end_time in whole seconds. Resume at the next second
    # so messages below the millisecond watermark are not skipped.
    end_time =
      if is_nil(token) and container["container_type"] == "chat" and
           is_integer(container["indexed_from_us"]),
         do: Integer.to_string(div(container["indexed_from_us"], 1_000_000) + 1)

    {token, end_time}
  end

  def commit_values(container, data, observed_us, all_rows, rows) do
    threads =
      if container["container_type"] == "chat" do
        for %{"thread_id" => thread_id, "chat_id" => chat_id} <- rows, thread_id != "" do
          %{"container_type" => "thread", "container_id" => thread_id, "chat_id" => chat_id}
        end
      else
        []
      end

    next = if data["has_more"] == true, do: blank_nil(data["page_token"])
    exhausted? = is_nil(next)

    oldest_us =
      all_rows
      |> Enum.map(fn {_item, row} -> row["create_time_us"] end)
      |> Enum.filter(&(&1 > 0))
      |> Enum.min(fn -> nil end)

    page = %{
      "oldest_us" => oldest_us,
      "observed_us" => observed_us,
      "page_token" => next,
      "exhausted" => exhausted?
    }

    {threads, page}
  end

  defp blank_nil(value) when is_binary(value) and value != "", do: value

  defp blank_nil(_value), do: nil
end
