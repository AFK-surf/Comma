defmodule SalixAgent.ModelReferencePrices do
  @moduledoc "Catalog reference prices for estimates, separate from billing and subscription charges."
  alias SalixAgent.Models
  alias SalixAgent.TaskRouting.Learner

  @prices Map.new(Models.list(), fn model ->
            price = model["price"]
            {model["id"], if(price, do: Map.put(price, "tiers", model["price_tiers"] || []))}
          end)
  @aliases Models.list()
           |> Enum.flat_map(fn model ->
             for route <- Map.values(model["routes"]), do: {route["model"], model["id"]}
           end)
           |> Map.new()
           |> Map.merge(Models.vertex_aliases())

  @names Map.new(Models.list(), &{&1["id"], &1["name"]})
  @context_tiers @prices
                 |> Map.values()
                 |> Enum.flat_map(&((&1 || %{})["tiers"] || []))
                 |> Enum.filter(&(get_in(&1, ["tier", "type"]) == "context"))
                 |> Enum.map(&get_in(&1, ["tier", "size"]))
                 |> Enum.uniq()
                 |> Enum.sort()

  def source, do: Models.generated_from()

  @doc "The catalog name of a model or of a provider's id for it, or nil."
  def name(model), do: @names[model] || @names[@aliases[model]]

  @doc "The prompt sizes above which some model's price changes, the smallest first."
  def context_tiers, do: @context_tiers

  @doc """
  The estimate of calls added up in `usage`, whose prompts all exceeded the
  first `tier` sizes of `context_tiers/0` and no more.
  """
  def estimate_calls(model, usage, tier) when tier >= 0 do
    price = @prices[model] || @prices[@aliases[model]]
    context = if tier > 0, do: Enum.at(@context_tiers, tier - 1) + 1, else: 0
    if price, do: estimate_price(price, usage, context)
  end

  def estimate(model, usage) do
    price = @prices[model] || @prices[@aliases[model]]
    if price, do: estimate_price(price, usage)
  end

  @doc """
  Whether a call's token counters were observed. Only the Responses parser sets
  the flags. A NULL flag comes from the other parsers and from historical rows,
  and nonzero counters are then the only evidence: they default to 0 when absent.
  """
  def usage_reported?(usage) do
    case usage["usage_reported"] do
      true ->
        usage["prompt_tokens_reported"] != false and
          usage["completion_tokens_reported"] != false

      false ->
        false

      nil ->
        (usage["prompt_tokens"] || 0) + (usage["completion_tokens"] || 0) > 0
    end
  end

  @doc false
  def estimate_price(price, usage, context \\ nil) do
    input = usage["prompt_tokens"] || 0
    context = context || input
    output = usage["completion_tokens"] || 0
    read = usage["cache_read_input_tokens"] || 0
    write = usage["cache_write_input_tokens"] || 0

    rates =
      (price["tiers"] || [])
      |> Enum.filter(
        &(get_in(&1, ["tier", "type"]) == "context" and context > get_in(&1, ["tier", "size"]))
      )
      |> Enum.sort_by(&get_in(&1, ["tier", "size"]))
      |> Enum.reduce(price, &Map.merge(&2, &1))

    components = [
      {input - read - write, "input"},
      {output, "output"},
      {read, "cache_read"},
      {write, "cache_write"}
    ]

    # Without the cached counter, cached tokens would be charged the full input rate.
    if usage_reported?(usage) and usage["cache_read_tokens_reported"] != false and
         Enum.all?(components, fn {tokens, key} ->
           tokens >= 0 and (tokens == 0 or is_number(rates[key]))
         end) do
      cost =
        Learner.cost(
          %{
            "input_tokens" => input,
            "output_tokens" => output,
            "cache_read_input_tokens" => read,
            "cache_write_input_tokens" => write
          },
          Map.new(components, fn {_tokens, key} -> {key, rates[key] || 0} end)
        )

      # A one-hour cache write (part of the writes) costs twice the input price.
      hour = min(usage["cache_write_1h_input_tokens"] || 0, write)
      hour_rate = rates["cache_write_1h"] || 2 * (rates["input"] || 0)
      cost + hour * (hour_rate - (rates["cache_write"] || 0)) / 1_000_000
    end
  end
end
