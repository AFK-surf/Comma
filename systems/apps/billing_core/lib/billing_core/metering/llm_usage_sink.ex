defmodule BillingCore.Metering.LLMUsageSink do
  @moduledoc """
  Background LLM usage delivery. Failed batches stay in the bounded ETS queue.
  Repeated rows preserve their version and source key. Ledger debits are idempotent.
  """

  require Logger

  @terminal_charge_errors [
    :team_workspace_member_cap_missing,
    :team_workspace_member_suspended
  ]

  def insert(entries) do
    Enum.reduce_while(entries, {:ok, 0}, fn %{row: row, fact: fact}, {:ok, count} ->
      case BillingCore.LLMMetering.deliver(row, fact) do
        :ok ->
          {:cont, {:ok, count + 1}}

        {:ok, _} ->
          {:cont, {:ok, count + 1}}

        {:pending, _} ->
          {:cont, {:ok, count + 1}}

        {:error, reason} when reason in @terminal_charge_errors ->
          Logger.warning(
            "llm usage sink dropping terminal rejected charge reason=#{inspect(reason)} source_key=#{inspect(fact[:source_key] || fact["source_key"])}"
          )

          {:cont, {:ok, count + 1}}

        error ->
          {:halt, error}
      end
    end)
  end
end
