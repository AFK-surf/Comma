defmodule SalixWeb.LLMUsageRollup do
  @moduledoc """
  Keeps the hourly usage projection (`SalixStore.LLMUsage`) of Comma for
  Teams model calls. Each pass claims the latest day that is due, reads that
  UTC day of every tenant from ClickHouse in one query
  (`SalixAnalytics.AgentTelemetryQueries.usage_hours/2`), prices it at list
  prices, names each Session's Conversation and, for a call that names no
  person, the person whose Task it is, then replaces the day. The load does
  not grow with the number of Groups: one read per day, and a day is read
  again at most every five minutes until it is settled.
  """

  use SystemsRuntime.Server
  require Logger

  alias SalixAgent.ModelReferencePrices
  alias SalixAnalytics.AgentTelemetryQueries
  alias SalixStore.LLMUsage

  @busy_ms 1_000
  @idle_ms 60_000
  @prune_ms 6 * 60 * 60 * 1_000
  @sums ~w(calls unpriced_calls input output cache_read cache_write cost)a
  @read_many 200

  def start_link(opts \\ []),
    do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    schedule(:tick, 5_000)
    schedule(:prune, 60_000)
    {:ok, nil}
  end

  @impl true
  def handle_info(:tick, last_error) do
    case run_once(SystemsClock.utc_now()) do
      :ok ->
        schedule(:tick, @busy_ms)
        {:noreply, nil}

      :idle ->
        schedule(:tick, @idle_ms)
        {:noreply, nil}

      {:error, reason} ->
        if reason != last_error,
          do: Logger.warning("LLM usage rollup failed: #{inspect(reason)}")

        schedule(:tick, @idle_ms)
        {:noreply, reason}
    end
  end

  def handle_info(:prune, state) do
    LLMUsage.prune(SystemsClock.utc_now())
    schedule(:prune, @prune_ms)
    {:noreply, state}
  end

  @doc "Reads and replaces one due day: `:ok`, `:idle` when none is due, or the error."
  @spec run_once(DateTime.t()) :: :ok | :idle | {:error, term()}
  def run_once(now) do
    case LLMUsage.claim(now) do
      :none ->
        :idle

      {:error, _} = error ->
        error

      {:ok, claim} ->
        with {:ok, calls} <- read(claim.day),
             {:ok, rows} <- attribute(hours(calls)),
             :ok <- LLMUsage.replace(claim, rows, now) do
          :ok
        else
          {:error, :claim_lost} ->
            :ok

          # A deployment without analytics has nothing to add up: no day is
          # written or settled, and the claim waits ever longer.
          {:error, :not_configured} ->
            LLMUsage.failed(claim, now)
            :idle

          {:error, reason} ->
            LLMUsage.failed(claim, now)
            {:error, reason}
        end
    end
  end

  defp read(day),
    do: AgentTelemetryQueries.usage_hours(day, ModelReferencePrices.context_tiers())

  @doc false
  # The calls of one hour, Session, model, person and account as one row, priced.
  def hours(calls) do
    calls
    |> Enum.map(&priced/1)
    |> Enum.group_by(
      &Map.take(&1, [:tenant_id, :group_id, :hour, :session_id, :model, :requester, :account_id])
    )
    |> Enum.map(fn {key, parts} ->
      parts
      |> Enum.reduce(Map.new(@sums, &{&1, 0}), fn part, sum ->
        Map.new(@sums, &{&1, sum[&1] + part[&1]})
      end)
      |> Map.merge(key)
      |> Map.put(:recorded, Enum.any?(parts, & &1.recorded))
    end)
  end

  defp priced(call) do
    model = text(call["model_id"])
    calls = int(call["calls"])

    usage = %{
      "prompt_tokens" => int(call["input"]),
      "completion_tokens" => int(call["output"]),
      "cache_read_input_tokens" => int(call["cache_read"]),
      "cache_write_input_tokens" => int(call["cache_write"])
    }

    cost =
      if truthy?(call["reported"]),
        do: ModelReferencePrices.estimate_calls(model, usage, int(call["tier"]))

    %{
      tenant_id: text(call["tenant_id"]),
      group_id: text(call["group_id"]),
      hour: DateTime.from_unix!(int(call["hour"])),
      session_id: text(call["session"]),
      model: model,
      requester: text(call["person"]),
      account_id: text(call["account"]),
      recorded: truthy?(call["recorded"]),
      calls: calls,
      unpriced_calls: if(is_number(cost), do: 0, else: calls),
      input: usage["prompt_tokens"],
      output: usage["completion_tokens"],
      cache_read: usage["cache_read_input_tokens"],
      cache_write: usage["cache_write_input_tokens"],
      cost: if(is_number(cost), do: cost / 1, else: 0.0)
    }
  end

  @doc false
  # Each row's Conversation, and for a row that names nobody, the person whose
  # Task it is. The key keeps the person the call named (`recorded_requester`).
  def attribute(rows) do
    sessions = for %{session_id: s, group_id: g} <- rows, s != "", g != "", do: {g, s}

    with {:ok, conversations} <- LLMUsage.conversations(sessions),
         {:ok, owners} <- owners(conversations) do
      {:ok,
       Enum.map(rows, fn row ->
         conversation = conversations[{row.group_id, row.session_id}] || ""

         requester =
           if row.requester == "",
             do: owners[{row.group_id, conversation}] || "",
             else: row.requester

         Map.merge(row, %{
           conversation_id: conversation,
           requester: requester,
           recorded_requester: row.requester
         })
       end)}
    end
  end

  # The person whose Task each Conversation is, when it says. A read that
  # fails fails the pass: a day settled without them would keep no person.
  defp owners(conversations) do
    conversations
    |> Enum.map(fn {{group, _session}, conversation} -> {group, conversation} end)
    |> Enum.uniq()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {group, ids} ->
      Enum.map(Enum.chunk_every(ids, @read_many), &{group, &1})
    end)
    |> Enum.reduce_while({:ok, %{}}, fn {group, chunk}, {:ok, found} ->
      case SalixIM.ConversationPGStore.read_many(group, chunk) do
        {:ok, records} ->
          {:cont,
           {:ok,
            Enum.reduce(records, found, fn {id, record}, found ->
              case get_in(record, ["source_refs", "ifc_requester"]) do
                person when is_binary(person) and person != "" ->
                  Map.put(found, {group, id}, person)

                _nobody ->
                  found
              end
            end)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp schedule(message, after_ms),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), message, after_ms)

  defp text(value) when is_binary(value), do: value
  defp text(_value), do: ""

  defp int(value) when is_integer(value), do: value
  defp int(value) when is_float(value), do: trunc(value)

  defp int(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp int(_value), do: 0

  defp truthy?(value), do: value in [true, 1, "1", "true"]
end
