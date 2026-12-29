defmodule BillingCore.Entitlements.Policy do
  @moduledoc """
  Normalizer for billing entitlement policy snapshots.

  `llm_models` stays in persisted grant snapshots and in the immutable
  package-version terms comparison. It does not decide which hosted models an
  account may use: `BillingCore.HostedModels` is that authority
  (docs/billing-models.md#hosted-model-allowance). An unrestricted grant, such
  as a signup grant, makes the merged `llm_models` unrestricted, so a model
  limit written here would not hold.

  `usage_credits.credit_multipliers` prices usage that a grant pays for:
  `"<resource_kind>:<catalog model or sku>"` maps to the credits that the grant
  spends for each credit of list price. Keys match exactly, and
  `"<resource_kind>:*"` prices the rest of that kind; no other wildcard is
  accepted. A value is a decimal string whose reciprocal also has a finite
  decimal form, such as `"0.125"`, so that the ledger stores every amount
  exactly. `"0.3"` and `"3"` are refused.

  `usage_credits.external_api` is `true` only on a grant that may pay for usage
  on the `external_api` channel. An absent key means `false`.
  """

  @default %{
    "version" => 1,
    "usage_credits" => %{"mode" => "metered"},
    "llm_models" => %{"mode" => "unrestricted", "models" => []},
    "vm_concurrency" => %{"mode" => "unrestricted", "limit" => nil},
    "storage_hard_cap" => %{"mode" => "unrestricted", "bytes" => nil}
  }

  @external_api_channel "external_api"

  @max_multiplier_bytes 64
  @max_multiplier_coefficient 1_000_000_000
  @max_multiplier_exponent 12

  @spec default() :: map()
  def default, do: @default

  @spec normalize(map() | nil) :: {:ok, map()} | {:error, term()}
  def normalize(nil), do: {:ok, default()}
  def normalize(%{} = policy), do: normalize_policy(policy)
  def normalize(_policy), do: {:error, :invalid_policy}

  @spec normalize!(map() | nil) :: map()
  def normalize!(policy) do
    case normalize(policy) do
      {:ok, normalized} -> normalized
      {:error, reason} -> raise ArgumentError, "invalid entitlement policy: #{inspect(reason)}"
    end
  end

  @spec merge_active([map()]) :: map()
  def merge_active(policies) when is_list(policies) do
    normalized =
      policies
      |> Enum.map(&normalize/1)
      |> Enum.flat_map(fn
        {:ok, policy} -> [policy]
        {:error, _reason} -> []
      end)

    usage_mode = active_usage_mode(normalized)

    default()
    |> Map.put("usage_credits", %{"mode" => Atom.to_string(usage_mode)})
    |> Map.put("llm_models", merge_llm_models(normalized))
    |> Map.put("vm_concurrency", merge_limit(normalized, "vm_concurrency", "limit"))
    |> Map.put("storage_hard_cap", merge_limit(normalized, "storage_hard_cap", "bytes"))
  end

  def merge_active(_policies), do: default()

  @spec active_usage_mode([atom() | String.t() | map()]) :: :metered | :unlimited_metered
  def active_usage_mode(values) when is_list(values) do
    if Enum.any?(values, &(usage_mode(&1) == :unlimited_metered)) do
      :unlimited_metered
    else
      :metered
    end
  end

  def active_usage_mode(_values), do: :metered

  @spec usage_mode(map() | atom() | String.t() | nil) :: :metered | :unlimited_metered
  def usage_mode(%{} = policy) do
    usage_credits = policy["usage_credits"] || policy[:usage_credits] || %{}

    case usage_credits["mode"] || usage_credits[:mode] || "metered" do
      "unlimited_metered" -> :unlimited_metered
      :unlimited_metered -> :unlimited_metered
      _ -> :metered
    end
  end

  def usage_mode("unlimited_metered"), do: :unlimited_metered
  def usage_mode(:unlimited_metered), do: :unlimited_metered
  def usage_mode(_value), do: :metered

  @doc "Whether usage on this channel is an external API call."
  @spec external_api?(atom() | String.t() | nil) :: boolean()
  def external_api?(channel), do: channel in [@external_api_channel, :external_api]

  @doc """
  The credits that a grant with this policy spends for each credit of list
  price. The catalog model decides before the sku, so that a call served by
  another provider keeps its multiplier, and `"<resource_kind>:*"` decides last.
  Usage without an entry costs 1.

  With `channel: "external_api"` the `"<resource_kind>:*"` entry does not apply:
  only an exact entry discounts an external API call.
  """
  @spec credit_multiplier(
          map() | nil,
          atom() | String.t() | nil,
          String.t() | nil,
          String.t() | nil,
          keyword()
        ) :: Decimal.t()
  def credit_multiplier(policy, resource_kind, sku, catalog_model \\ nil, opts \\ []) do
    with %{} = policy <- policy,
         %{} = usage_credits <- policy["usage_credits"] || policy[:usage_credits],
         %{} = multipliers <-
           usage_credits["credit_multipliers"] || usage_credits[:credit_multipliers],
         value when is_binary(value) <-
           multiplier_entry(multipliers, resource_kind, catalog_model) ||
             multiplier_entry(multipliers, resource_kind, sku) ||
             kind_multiplier_entry(multipliers, resource_kind, opts[:channel]),
         {:ok, multiplier} <- parse_multiplier(value) do
      multiplier
    else
      _ -> Decimal.new(1)
    end
  end

  # A model named "*" must not reach the entry for the whole kind.
  defp multiplier_entry(_multipliers, _resource_kind, target) when target in [nil, "", "*"],
    do: nil

  defp multiplier_entry(multipliers, resource_kind, target),
    do: multipliers["#{resource_kind}:#{target}"]

  defp kind_multiplier_entry(multipliers, resource_kind, channel) do
    unless external_api?(channel), do: multipliers["#{resource_kind}:*"]
  end

  defp merge_llm_models([]), do: @default["llm_models"]

  defp merge_llm_models(policies) do
    llm_policies = Enum.map(policies, & &1["llm_models"])

    if Enum.any?(llm_policies, &(&1["mode"] == "unrestricted")) do
      @default["llm_models"]
    else
      models =
        llm_policies
        |> Enum.flat_map(&(&1["models"] || []))
        |> Enum.uniq()

      %{"mode" => "allowlist", "models" => models}
    end
  end

  defp merge_limit([], policy_key, _value_key), do: @default[policy_key]

  defp merge_limit(policies, policy_key, value_key) do
    limit_policies = Enum.map(policies, & &1[policy_key])

    if Enum.any?(limit_policies, &(&1["mode"] == "unrestricted")) do
      @default[policy_key]
    else
      value =
        limit_policies
        |> Enum.map(& &1[value_key])
        |> Enum.reject(&is_nil/1)
        |> Enum.max(fn -> 0 end)

      %{"mode" => "limit", value_key => value}
    end
  end

  defp normalize_policy(policy) do
    with {:ok, usage_credits} <-
           normalize_usage_credits(policy["usage_credits"] || policy[:usage_credits]),
         {:ok, llm_models} <- normalize_allowlist(policy["llm_models"] || policy[:llm_models]),
         {:ok, vm_concurrency} <-
           normalize_limit(policy["vm_concurrency"] || policy[:vm_concurrency], "limit"),
         {:ok, storage_hard_cap} <-
           normalize_limit(policy["storage_hard_cap"] || policy[:storage_hard_cap], "bytes") do
      {:ok,
       %{
         "version" => 1,
         "usage_credits" => usage_credits,
         "llm_models" => llm_models,
         "vm_concurrency" => vm_concurrency,
         "storage_hard_cap" => storage_hard_cap
       }}
    end
  end

  defp normalize_usage_credits(nil), do: {:ok, @default["usage_credits"]}

  defp normalize_usage_credits(%{} = attrs) do
    mode = to_string(attrs["mode"] || attrs[:mode] || "metered")

    case mode do
      "metered" ->
        with {:ok, usage_credits} <- with_resource_kinds(%{"mode" => "metered"}, attrs),
             {:ok, usage_credits} <- with_credit_multipliers(usage_credits, attrs),
             do: with_external_api(usage_credits, attrs)

      "unlimited_metered" ->
        with_external_api(%{"mode" => "unlimited_metered"}, attrs)

      _ ->
        {:error, {:invalid_usage_credits, attrs}}
    end
  end

  defp normalize_usage_credits(other), do: {:error, {:invalid_usage_credits, other}}

  defp with_resource_kinds(usage_credits, attrs) do
    case attrs["resource_kinds"] || attrs[:resource_kinds] do
      nil ->
        {:ok, usage_credits}

      [_ | _] = kinds ->
        if Enum.all?(kinds, &valid_string?/1),
          do: {:ok, Map.put(usage_credits, "resource_kinds", Enum.uniq(kinds))},
          else: {:error, {:invalid_usage_credits, attrs}}

      _ ->
        {:error, {:invalid_usage_credits, attrs}}
    end
  end

  defp with_credit_multipliers(usage_credits, attrs) do
    # Only an absent key means no multipliers: `false` or null is a mistake.
    case fetch_configured(attrs, "credit_multipliers", :credit_multipliers) do
      :error ->
        {:ok, usage_credits}

      {:ok, %{} = multipliers} when map_size(multipliers) > 0 ->
        entries = for {key, value} <- multipliers, do: {key, parse_multiplier(value)}

        if Enum.all?(entries, fn {key, parsed} -> multiplier_key?(key) and parsed != :error end) do
          normalized =
            Map.new(entries, fn {key, {:ok, multiplier}} ->
              {key, Decimal.to_string(multiplier)}
            end)

          {:ok, Map.put(usage_credits, "credit_multipliers", normalized)}
        else
          {:error, {:invalid_credit_multipliers, attrs}}
        end

      _ ->
        {:error, {:invalid_credit_multipliers, attrs}}
    end
  end

  # An absent key stays absent, so older snapshots keep their shape.
  defp with_external_api(usage_credits, attrs) do
    case fetch_configured(attrs, "external_api", :external_api) do
      :error -> {:ok, usage_credits}
      {:ok, value} when is_boolean(value) -> {:ok, Map.put(usage_credits, "external_api", value)}
      _ -> {:error, {:invalid_usage_credits, attrs}}
    end
  end

  defp fetch_configured(attrs, key, atom_key) do
    with :error <- Map.fetch(attrs, key), do: Map.fetch(attrs, atom_key)
  end

  # `*` is accepted only as the whole target: `"llm:*"`, never `"llm:gpt-*"`.
  defp multiplier_key?(key),
    do: is_binary(key) and String.valid?(key) and key =~ ~r/\A[^\s:*]+:(?:\*|[^\s*]+)\z/u

  # A multiplier in lowest terms. Its reciprocal is finite only when the
  # coefficient has no prime factor besides 2 and 5.
  defp parse_multiplier(value)
       when is_binary(value) and byte_size(value) <= @max_multiplier_bytes do
    with {%Decimal{sign: 1, coef: coefficient, exp: exponent}, ""}
         when is_integer(coefficient) and coefficient > 0 <- Decimal.parse(value),
         {coefficient, tens} = divide_out(coefficient, 10),
         exponent = exponent + tens,
         true <- coefficient <= @max_multiplier_coefficient,
         true <- abs(exponent) <= @max_multiplier_exponent,
         {without_twos, _} = divide_out(coefficient, 2),
         {1, _} <- divide_out(without_twos, 5) do
      {:ok, Decimal.new(1, coefficient, exponent)}
    else
      _ -> :error
    end
  end

  defp parse_multiplier(_value), do: :error

  defp divide_out(value, factor, count \\ 0)

  defp divide_out(value, factor, count) when rem(value, factor) == 0,
    do: divide_out(div(value, factor), factor, count + 1)

  defp divide_out(value, _factor, count), do: {value, count}

  defp normalize_allowlist(nil), do: {:ok, @default["llm_models"]}

  defp normalize_allowlist(%{} = attrs) do
    mode = to_string(attrs["mode"] || attrs[:mode] || "unrestricted")
    models = attrs["models"] || attrs[:models] || []

    cond do
      mode == "unrestricted" ->
        {:ok, @default["llm_models"]}

      mode == "allowlist" and is_list(models) and Enum.all?(models, &valid_string?/1) ->
        {:ok, %{"mode" => mode, "models" => Enum.uniq(models)}}

      true ->
        {:error, {:invalid_llm_models, attrs}}
    end
  end

  defp normalize_allowlist(other), do: {:error, {:invalid_llm_models, other}}

  defp normalize_limit(nil, key), do: {:ok, @default[limit_policy_key(key)]}

  defp normalize_limit(%{} = attrs, value_key) do
    mode = to_string(attrs["mode"] || attrs[:mode] || "unrestricted")
    value = attrs[value_key] || attrs[String.to_atom(value_key)]

    cond do
      mode == "unrestricted" ->
        {:ok, %{"mode" => "unrestricted", value_key => nil}}

      mode == "limit" and is_integer(value) and value >= 0 ->
        {:ok, %{"mode" => "limit", value_key => value}}

      true ->
        {:error, {:invalid_limit, value_key, attrs}}
    end
  end

  defp normalize_limit(other, key), do: {:error, {:invalid_limit, key, other}}

  defp limit_policy_key("limit"), do: "vm_concurrency"
  defp limit_policy_key("bytes"), do: "storage_hard_cap"

  defp valid_string?(value), do: is_binary(value) and String.trim(value) != ""
end
