defmodule SalixAgent.LLMMetering do
  @moduledoc """
  Runtime LLM metering behaviour.

  Production can configure `:salix_agent, :llm_metering_mod`; tests can install a
  process fake. The default implementation is no-op so runtime behaviour is
  unchanged until BillingCore is wired in.
  """

  @callback before_llm_call(map()) :: {:ok, map()} | :ok | {:error, term()}
  @callback after_llm_call(map()) :: {:ok, map()} | :ok | {:error, term()}

  def before_llm_call(fact), do: safe_call(:before_llm_call, fact)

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
  The dispatch option that asks `platform_admit/1` before a platform key
  serves a platform Router's route in `deduct` billing
  (`SalixAgent.AccountPool`).
  """
  @spec platform_admit_fun(map()) :: (-> :ok | {:ok, map()} | {:error, term()})
  def platform_admit_fun(fact) when is_map(fact), do: fn -> platform_admit(fact) end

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
  def platform_admit(fact) when is_map(fact) do
    fact =
      Map.merge(fact, %{
        credential_scope: "platform",
        tenant_account_pool: false,
        settlement: "deduct",
        source_key: "#{fact[:request_id] || fact[:source_key]}:platform"
      })

    case before_llm_call(fact) do
      :ok ->
        :ok

      {:ok, decision} when is_map(decision) ->
        {:ok, decision}

      {:ok, _decision} ->
        :ok

      {:error, {:billing_unavailable, decision}} when is_map(decision) ->
        {:error, preserve_platform_admit_decision(decision, fact)}

      {:error, {:billing_unavailable, decision}} ->
        {:error, decision}

      {:error, _reason} ->
        {:error, %{reason: "fee_control_error"}}
    end
  end

  defp preserve_platform_admit_decision(decision, fact) do
    decision =
      if is_nil(Map.get(decision, :settlement) || Map.get(decision, "settlement")) do
        put_decision_key(decision, :settlement, "deduct")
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
  """
  def served_by(fact, %{"model_account_id" => account} = meta) when is_binary(account),
    do:
      fact
      |> Map.put(:model_account_id, account)
      |> served_by(Map.delete(meta, "model_account_id"))

  def served_by(fact, %{"funding" => %{"scope" => "platform", "billing" => billing} = funding})
      when billing in ["record", "deduct"] do
    fact =
      case funding["admission_decision"] do
        decision when is_map(decision) -> capture_decision(fact, {:ok, decision})
        _ -> fact
      end

    fact
    |> Map.delete(:billing_exemption)
    |> Map.merge(%{
      credential_scope: "platform",
      tenant_account_pool: false,
      settlement: billing
    })
  end

  def served_by(fact, _meta), do: fact

  def after_llm_call(fact) do
    SystemsObservability.Trace.with_span(
      :salix_round_metering,
      %{component: "salix_agent", surface: SystemsObservability.Context.current_surface()},
      fn -> safe_call(:after_llm_call, fact) end
    )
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
