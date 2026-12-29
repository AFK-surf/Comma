defmodule BillingCore.Metering.LLMUsageSink do
  @moduledoc """
  Background LLM usage delivery. Each entry is processed independently so a
  poison-pill row or single-account failure never head-of-line blocks other
  accounts in the batch. Repeated rows preserve their version and source key.
  Ledger debits are idempotent.
  """

  require Logger

  @terminal_charge_errors [
    :team_workspace_member_cap_missing,
    :team_workspace_member_suspended
  ]

  @non_retryable_exceptions [
    ArgumentError,
    KeyError,
    FunctionClauseError,
    CaseClauseError,
    MatchError,
    BadMapError,
    BadStructError,
    Protocol.UndefinedError,
    UndefinedFunctionError
  ]

  def insert(entries) when is_list(entries) do
    {ok_count, failed_indices_rev} =
      entries
      |> Enum.with_index()
      |> Enum.reduce({0, []}, fn {entry, idx}, {ok_acc, failed_acc} ->
        case deliver_entry(entry) do
          :ok -> {ok_acc + 1, failed_acc}
          :drop -> {ok_acc + 1, failed_acc}
          :retry -> {ok_acc, [idx | failed_acc]}
        end
      end)

    case Enum.reverse(failed_indices_rev) do
      [] -> {:ok, ok_count}
      failed_indices -> {:partial, ok_count, failed_indices}
    end
  end

  defp deliver_entry(%{fact: fact, analytics_dispatched: true} = entry) when is_map(fact) do
    classify_result(BillingCore.LLMMetering.deliver_charge(fact), entry)
  rescue
    exception ->
      handle_exception(exception, entry)
  catch
    kind, reason ->
      Logger.warning(
        "llm usage sink delivery exited kind=#{inspect(kind)} reason=#{inspect(reason)} source_key=#{inspect(entry_source_key(entry))}"
      )

      :retry
  end

  defp deliver_entry(%{row: row, fact: fact} = entry) when is_map(fact) do
    classify_result(BillingCore.LLMMetering.deliver(row, fact), entry)
  rescue
    exception ->
      handle_exception(exception, entry)
  catch
    kind, reason ->
      Logger.warning(
        "llm usage sink delivery exited kind=#{inspect(kind)} reason=#{inspect(reason)} source_key=#{inspect(entry_source_key(entry))}"
      )

      :retry
  end

  defp deliver_entry(entry) do
    Logger.warning(
      "llm usage sink dropping malformed entry source_key=#{inspect(entry_source_key(entry))}"
    )

    :drop
  end

  defp classify_result(:ok, _entry), do: :ok
  defp classify_result({:ok, _}, _entry), do: :ok
  defp classify_result({:pending, _}, _entry), do: :ok

  defp classify_result({:error, reason}, entry) when reason in @terminal_charge_errors do
    Logger.warning(
      "llm usage sink dropping terminal rejected charge reason=#{inspect(reason)} source_key=#{inspect(entry_source_key(entry))}"
    )

    :drop
  end

  defp classify_result({:error, {exception_mod, _message}} = error, entry)
       when exception_mod in @non_retryable_exceptions do
    Logger.warning(
      "llm usage sink dropping non-retryable error reason=#{inspect(error)} source_key=#{inspect(entry_source_key(entry))}"
    )

    :drop
  end

  defp classify_result({:error, reason}, entry) do
    Logger.warning(
      "llm usage sink transient delivery failure reason=#{inspect(reason)} source_key=#{inspect(entry_source_key(entry))}"
    )

    :retry
  end

  defp classify_result(other, entry) do
    Logger.warning(
      "llm usage sink unexpected delivery result result=#{inspect(other)} source_key=#{inspect(entry_source_key(entry))}"
    )

    :retry
  end

  defp handle_exception(exception, entry) do
    if exception.__struct__ in @non_retryable_exceptions do
      Logger.warning(
        "llm usage sink dropping non-retryable exception error=#{inspect(exception.__struct__)} source_key=#{inspect(entry_source_key(entry))}"
      )

      :drop
    else
      Logger.warning(
        "llm usage sink transient exception error=#{inspect(exception.__struct__)} source_key=#{inspect(entry_source_key(entry))}"
      )

      :retry
    end
  end

  defp entry_source_key(%{fact: fact}) when is_map(fact),
    do: fact[:source_key] || fact["source_key"]

  defp entry_source_key(_), do: nil
end
