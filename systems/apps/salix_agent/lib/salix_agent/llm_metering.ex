defmodule SalixAgent.LLMMetering do
  @moduledoc """
  Runtime LLM metering behaviour.

  Production can configure `:salix_agent, :llm_metering_mod`; tests can install a
  process fake. The default implementation is no-op so runtime behaviour is
  unchanged until BillingCore is wired in.
  """

  @callback before_llm_call(map()) :: {:ok, map()} | :ok | {:error, term()}
  @callback after_llm_call(map()) :: {:ok, map()} | :ok | {:error, term()}

  @doc """
  The hosted model allowance check alone (`BillingCore.LLMMetering.admit_model/1`),
  for a platform key that serves a platform Router's request in `record`
  billing, which asks no fee check.
  """
  @callback admit_model(map()) :: :ok | {:error, term()}
  @callback check_route_pricing(map()) :: :ok | {:error, term()}
  @optional_callbacks admit_model: 1, check_route_pricing: 1

  def before_llm_call(fact), do: safe_call(:before_llm_call, with_catalog_id(fact))

  @doc """
  The fee check before a proxied LLM call (the site LLM proxy and
  `SalixWeb.LLMProxy`). It fails closed:

    * `{:ok, fact}`: the call may go on. `fact` carries the decision
      (`capture_decision/2`) and a `request_id`, which `platform_admit/1`
      and the meter record share.
    * `{:error, :billing_owner_missing}`: the call is not tenant-funded and
      names no billing account, so nothing could pay for it.
    * `{:error, {:billing_unavailable, decision}}`: the fee check refused.
    * `{:error, {:billing_check_unavailable, reason}}`: the fee check failed,
      raised or timed out. The caller may retry later.

  `tenant_funded: true` marks a call that the Tenant's own credentials pay
  for (`tenant_funded_route?/1`). It needs no billing account, and a failed
  fee check does not stop it.
  """
  @spec admit(map(), keyword()) ::
          {:ok, map()}
          | {:error, :billing_owner_missing}
          | {:error, {:billing_unavailable, term()}}
          | {:error, {:billing_check_unavailable, term()}}
  def admit(fact, opts \\ []) when is_map(fact) do
    tenant_funded? = Keyword.get(opts, :tenant_funded, false) == true
    fact = Map.put_new_lazy(fact, :request_id, &new_request_id/0)

    if not tenant_funded? and not present?(fact[:billing_account_id]) do
      {:error, :billing_owner_missing}
    else
      case before_llm_call(fact) do
        :ok ->
          {:ok, capture_decision(fact, :ok)}

        {:ok, _decision} = decision ->
          {:ok, capture_decision(fact, decision)}

        {:error, {:billing_unavailable, _decision}} = refused ->
          refused

        _failed when tenant_funded? ->
          {:ok, capture_decision(fact, nil)}

        {:error, reason} ->
          {:error, {:billing_check_unavailable, reason}}

        other ->
          {:error, {:billing_check_unavailable, {:unexpected_result, other}}}
      end
    end
  end

  @doc """
  Whether the Tenant's own credentials pay for a resolved route: its
  account pool, or its own Profiles (`credential_scope` `tenant`), and not
  a platform Router's route, whose platform keys spend platform credits.
  """
  @spec tenant_funded_route?(term()) :: boolean()
  def tenant_funded_route?(llm) when is_map(llm) or is_list(llm) do
    not SalixAgent.AccountPool.platform_route?(llm) and
      (SalixAgent.AccountPool.owns_route?(llm) or route_scope(llm) == "tenant")
  end

  def tenant_funded_route?(_llm), do: false

  @doc """
  Resolves the billing context for system work run for `agent_id`.

  Keeps the first non-blank `billing_account_id` from `billing_context`
  (string or atom key, normalized to the single string key), falls back to the
  Group's `billing_owner` via `SalixAgent.GroupContext`, allows a tenant-funded
  route (`tenant_funded_route?/1`) without an account, and otherwise fails
  closed with `{:error, :billing_owner_missing}`.
  """
  @spec resolve_billing_context(String.t(), map() | nil, term()) ::
          {:ok, map()} | {:error, :billing_owner_missing}
  def resolve_billing_context(agent_id, billing_context, llm_opts) do
    context = with_billing_account(billing_context || %{})

    cond do
      billing_account?(context) ->
        {:ok, context}

      owner = group_billing_owner(agent_id) ->
        {:ok, Map.merge(context, with_billing_account(owner))}

      tenant_funded_route?(llm_opts) ->
        {:ok, context}

      true ->
        {:error, :billing_owner_missing}
    end
  end

  defp with_billing_account(%{} = context) do
    account =
      Enum.find([context["billing_account_id"], context[:billing_account_id]], &present?/1)

    context = Map.delete(context, :billing_account_id)

    if account,
      do: Map.put(context, "billing_account_id", String.trim(account)),
      else: Map.delete(context, "billing_account_id")
  end

  defp with_billing_account(_context), do: %{}

  defp group_billing_owner(agent_id) do
    group_id = SalixStore.Ids.group_id_from_agent!(agent_id)
    tenant_id = SalixStore.Ids.tenant_id_from_group!(group_id)

    case SalixAgent.GroupContext.get(group_id, tenant_id) do
      {:ok, %{"billing_owner" => %{} = owner}} ->
        if billing_account?(with_billing_account(owner)), do: owner

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp billing_account?(%{"billing_account_id" => id}), do: present?(id)
  defp billing_account?(_context), do: false

  @doc """
  The dispatch option (`platform_admit`) that `SalixAgent.AccountPool` asks
  before a platform key serves a platform Router's route, with the route's
  billing: `deduct` asks the fee check (`platform_admit/1`), `record` the
  hosted model allowance alone (`platform_model_admit/1`). Every entry that
  dispatches a platform Router's route sets it; without it the platform keys
  of either billing do not serve, and the Tenant's own Profiles stay
  candidates.
  """
  @spec platform_admit_fun(map()) :: (String.t() -> :ok | {:ok, map()} | {:error, term()})
  def platform_admit_fun(fact) when is_map(fact) do
    fn
      "record" -> platform_model_admit(fact)
      nil -> platform_admit(fact, nil)
      _deduct -> platform_admit(fact)
    end
  end

  defp route_scope(llm) do
    Enum.find_value(llm, fn
      {key, value} when key in [:credential_scope, "credential_scope"] -> value
      _ -> nil
    end)
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp new_request_id do
    "req-" <> Base.encode16(SystemsRuntime.Proc.random_bytes(16), case: :lower)
  end

  def capture_decision(fact, {:ok, decision}) when is_map(decision) do
    fact =
      if Map.get(decision, :billing_exemption) == "free_router_model" or
           Map.get(decision, "billing_exemption") == "free_router_model" do
        Map.put(fact, :billing_exemption, "free_router_model")
      else
        Map.delete(fact, :billing_exemption)
      end

    fact
    |> put_decision_fact(:authorized_at, decision)
    |> put_decision_fact(:binding_version, decision)
  end

  def capture_decision(fact, _decision) do
    fact
    |> Map.delete(:billing_exemption)
    |> Map.delete(:authorized_at)
    |> Map.delete(:binding_version)
  end

  defp put_decision_fact(fact, key, decision) do
    value = Map.get(decision, key) || Map.get(decision, Atom.to_string(key))
    if is_nil(value), do: Map.delete(fact, key), else: Map.put(fact, key, value)
  end

  @doc """
  The fee check before a platform key serves a platform Router's request in
  `deduct` billing (`SalixAgent.PlatformRouter`): the request's meter fact,
  platform-funded and settled by `deduct`. Answers `:ok` or
  `{:error, decision}` for `SalixAgent.AccountPool`.
  """
  def platform_admit(fact, settlement \\ "deduct") when is_map(fact) do
    fact =
      fact
      |> Map.merge(%{
        credential_scope: "platform",
        tenant_account_pool: false,
        platform_route: true,
        source_key: "#{fact[:request_id] || fact[:source_key]}:platform"
      })
      |> then(fn map ->
        if settlement,
          do: Map.put(map, :settlement, settlement),
          else: Map.delete(map, :settlement)
      end)

    case before_llm_call(fact) do
      :ok ->
        :ok

      {:ok, decision} when is_map(decision) ->
        {:ok, decision}

      {:ok, _decision} ->
        :ok

      {:error, {:billing_unavailable, decision}} when is_map(decision) ->
        {:error, preserve_platform_admit_decision(decision, fact, settlement)}

      {:error, {:billing_unavailable, decision}} ->
        {:error, decision}

      {:error, _reason} ->
        {:error, %{reason: "fee_control_error"}}
    end
  end

  @doc """
  The hosted model allowance check before a platform key serves a platform
  Router's request in `record` billing (`SalixAgent.AccountPool`): the
  request's meter fact, platform-funded and settled by `record`. The
  platform records such a call at no charge, so no fee check runs, but a
  model outside the billing account's allowance is refused. Answers `:ok`
  or `{:error, decision}`, as `platform_admit/1` does.
  """
  def platform_model_admit(fact) when is_map(fact) do
    impl = impl()

    fact =
      Map.merge(fact, %{
        credential_scope: "platform",
        tenant_account_pool: false,
        settlement: "record"
      })

    result =
      if SystemsRuntime.Proc.ensure_loaded?(impl) and function_exported?(impl, :admit_model, 1),
        do: safe_call(:admit_model, with_catalog_id(fact)),
        else: :ok

    case result do
      :ok -> :ok
      {:error, {:billing_unavailable, decision}} -> {:error, decision}
      _failed -> {:error, %{reason: "hosted_model_policy_unavailable"}}
    end
  end

  @doc """
  Checks whether an outbound platform route `(provider, sku)` has complete
  active token pricing coverage (`BillingCore.LLMMetering.check_route_pricing/1`).
  Returns `:ok` or `{:error, decision}` for `SalixAgent.AccountPool`.
  """
  @spec check_platform_route_pricing(map()) :: :ok | {:error, map()}
  def check_platform_route_pricing(route) when is_map(route) do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and
         function_exported?(impl, :check_route_pricing, 1) do
      case safe_call(:check_route_pricing, route) do
        :ok ->
          :ok

        {:error, {:billing_unavailable, decision}} when is_map(decision) ->
          {:error, decision}

        {:error, decision} when is_map(decision) ->
          {:error, decision}

        _other ->
          {:error, %{reason: "pricing_lookup_unavailable"}}
      end
    else
      :ok
    end
  end

  defp preserve_platform_admit_decision(decision, fact, settlement) do
    decision =
      if is_binary(settlement) and
           is_nil(Map.get(decision, :settlement) || Map.get(decision, "settlement")) do
        put_decision_key(decision, :settlement, settlement)
      else
        decision
      end

    account_id = fact[:billing_account_id] || fact["billing_account_id"]

    if is_binary(account_id) and account_id != "" and
         is_nil(Map.get(decision, :billing_account_id) || Map.get(decision, "billing_account_id")) do
      put_decision_key(decision, :billing_account_id, account_id)
    else
      decision
    end
  end

  defp put_decision_key(%_{} = struct, key, value) do
    if Map.has_key?(struct, key), do: Map.put(struct, key, value), else: struct
  end

  defp put_decision_key(map, key, value) when is_map(map), do: Map.put(map, key, value)

  @doc """
  The meter fact of a dispatch, following what served it: a platform key on
  a platform Router's route (response meta `"funding"` scope `platform`) is
  platform-funded and settled by the Router's billing (`record` or `deduct`).
  `"model_account_id"` in the meta names the Tenant's account that served it.
  `"served_route"` carries the actual serving provider, model and protocol
  for internal metering, together with the logical model for billing.
  """
  def served_by(fact, %{"model_account_id" => account} = meta) when is_binary(account),
    do:
      fact
      |> Map.put(:model_account_id, account)
      |> served_by(Map.delete(meta, "model_account_id"))

  def served_by(fact, %{"served_route" => %{} = route} = meta),
    do:
      fact
      |> apply_served_route(route)
      |> served_by(Map.delete(meta, "served_route"))

  def served_by(fact, %{"funding" => %{"scope" => "platform"} = funding}) do
    fact =
      case funding["admission_decision"] do
        decision when is_map(decision) -> capture_decision(fact, {:ok, decision})
        _ -> fact
      end

    case funding["billing"] do
      billing when billing in ["record", "deduct"] ->
        fact
        |> Map.delete(:billing_exemption)
        |> Map.merge(%{
          credential_scope: "platform",
          tenant_account_pool: false,
          settlement: billing
        })

      _ ->
        Map.merge(fact, %{
          credential_scope: "platform",
          tenant_account_pool: false
        })
    end
  end

  def served_by(fact, _meta), do: fact

  defp apply_served_route(fact, route) do
    model = route["model"] || route[:model]

    fact
    |> with_catalog_id()
    |> put_served_route_field(:catalog_id, route["catalog_id"] || route[:catalog_id])
    |> put_served_route_field(:provider, route["provider"] || route[:provider])
    |> put_served_route_field(:model, model)
    |> put_served_sku(model)
    |> put_served_route_field(:protocol, route["protocol"] || route[:protocol])
  end

  defp put_served_route_field(fact, key, value) when is_binary(value) and value != "",
    do: Map.put(fact, key, value)

  defp put_served_route_field(fact, _key, _value), do: fact

  defp put_served_sku(fact, model) when is_binary(model) and model != "" do
    cond do
      Map.has_key?(fact, :sku) -> Map.put(fact, :sku, model)
      Map.has_key?(fact, "sku") -> Map.put(fact, "sku", model)
      true -> fact
    end
  end

  defp put_served_sku(fact, _model), do: fact

  def after_llm_call(fact) do
    SystemsObservability.Trace.with_span(
      :salix_round_metering,
      %{component: "salix_agent", surface: SystemsObservability.Context.current_surface()},
      fn -> safe_call(:after_llm_call, with_catalog_id(fact)) end
    )
  end

  defp with_catalog_id(fact) do
    id = fact[:catalog_id] || fact["catalog_id"] || fact[:catalog_model] || fact["catalog_model"]

    case id ||
           SalixAgent.Models.catalog_id(
             fact[:provider] || fact["provider"],
             fact[:model] || fact["model"] || fact[:sku] || fact["sku"]
           ) do
      {:ok, id} -> Map.put(fact, :catalog_id, id)
      id when is_binary(id) -> Map.put(fact, :catalog_id, id)
      _ -> fact
    end
  end

  defp impl, do: SystemsRuntime.get_env(:salix_agent, :llm_metering_mod, __MODULE__.Noop)

  defp safe_call(function, fact) do
    apply(impl(), function, [fact])
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defmodule Noop do
    @moduledoc false
    @behaviour SalixAgent.LLMMetering

    @impl true
    def before_llm_call(_fact), do: :ok

    @impl true
    def after_llm_call(_fact), do: :ok
  end
end
