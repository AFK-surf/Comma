defmodule SalixWeb.LLMUsageReport do
  @moduledoc """
  The Comma for Teams usage page's read of Salix: a span of the hourly
  projection (`SalixStore.LLMUsage.report/3`) with the names Salix holds:
  each model's catalog name, the title of the 200 costliest Conversations,
  and each model account's name. Bridge for Teams adds up the rows and names
  Agent Swarms and people. A read is a few indexed queries, whatever the
  number of calls.
  """

  alias SalixAgent.{ModelReferencePrices, SubscriptionStore}
  alias SalixStore.LLMUsage

  @titled 200
  @read_many 200

  @spec report(String.t(), [String.t()], map()) :: {:ok, map()} | {:error, term()}
  def report(tenant_id, group_ids, span) do
    with {:ok, usage} <- LLMUsage.report(tenant_id, group_ids, span) do
      {:ok,
       Map.put(usage, :names, %{
         models: models(usage.rows),
         conversations: conversations(usage.rows),
         accounts: accounts(tenant_id, usage.rows)
       })}
    end
  end

  @doc "The tokens of one Group since `from`, for its overview."
  def totals(tenant_id, group_id, from), do: LLMUsage.totals(tenant_id, group_id, from)

  defp models(rows) do
    for %{model: model} <- rows, model != "", uniq: true, into: %{} do
      {model, ModelReferencePrices.name(model) || model}
    end
  end

  # Accounts that cannot be read keep their ids alone, as the page shows them.
  defp accounts(tenant_id, rows) do
    with [_ | _] = ids <- for(%{account_id: id} <- rows, id != "", uniq: true, do: id),
         {:ok, names} <- SubscriptionStore.account_names(tenant_id, ids) do
      names
    else
      _none -> %{}
    end
  end

  # A Conversation that cannot be read keeps its id alone.
  defp conversations(rows) do
    rows
    |> Enum.reject(&(&1.conversation_id == ""))
    |> Enum.group_by(&{&1.group_id, &1.conversation_id}, & &1.cost)
    |> Enum.sort_by(fn {_key, costs} -> -Enum.sum(costs) end)
    |> Enum.take(@titled)
    |> Enum.map(&elem(&1, 0))
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {group, ids} ->
      ids
      |> Enum.chunk_every(@read_many)
      |> Enum.flat_map(fn chunk ->
        case SalixIM.ConversationPGStore.read_many(group, chunk) do
          {:ok, records} -> Enum.map(records, fn {id, record} -> {id, title(record)} end)
          _unavailable -> []
        end
      end)
    end)
    |> Enum.reject(&is_nil(elem(&1, 1)))
    |> Map.new()
  end

  defp title(%{"title" => title}) when is_binary(title) and title != "", do: title
  defp title(_record), do: nil
end
