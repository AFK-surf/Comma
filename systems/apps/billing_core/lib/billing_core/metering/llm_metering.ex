defmodule BillingCore.LLMMetering do
  @moduledoc """
  Production LLM metering adapter used by SalixAgent.LLMMetering.

  Production calls hand off analytics and authoritative Postgres charging to
  separate bounded ETS buffers without waiting for ClickHouse or charging.
  ClickHouse analytics writes are best-effort and never block Postgres debits.
  Graceful shutdown drains within the worker budget. Crashes can lose buffered
  usage. Retries retain the same billing source key.
  """

  require Logger

  def before_llm_call(fact) when is_map(fact) do
    account_id = billing_account_id(fact)

    if present?(account_id) and not tenant_funded?(fact) do
      with :ok <- admit_hosted_model(fact, account_id),
           {:ok, free?} <- free_router_call?(fact),
           free? = free? and is_nil(settlement(fact)),
           result <-
             BillingCore.FeeControl.authorize(%{
               billing_account_id: account_id,
               resource_kind: :llm,
               action: :start,
               provider: provider(fact),
               sku: sku(fact),
               catalog_model: catalog_model(fact),
               channel: get_nested(fact, :channel),
               mode: :enforce,
               repo: fact[:repo] || fact["repo"],
               sql_runner: fact[:sql_runner] || fact["sql_runner"],
               estimated_credits:
                 if(free?,
                   do: 0,
                   else: estimated_credits(fact, account_id)
                 ),
               typed_sink: fact[:fee_control_typed_sink] || fact["fee_control_typed_sink"],
               row_context: fee_context(fact),
               source: "llm_metering",
               source_key: "fee:llm:#{source_key(fact)}",
               settlement: settlement(fact)
             }) do
        case result do
          {:ok, %{allowed?: true} = decision} when free? ->
            {:ok, Map.put(decision, :billing_exemption, "free_router_model")}

          {:ok, %{allowed?: true} = decision} ->
            if skip_pricing_check?(fact, decision) do
              {:ok, decision}
            else
              case check_route_pricing(fact) do
                :ok -> {:ok, decision}
                {:error, {:billing_unavailable, _denial}} = refused -> refused
              end
            end

          {:ok, decision} ->
            {:error, {:billing_unavailable, decision}}

          error ->
            error
        end
      end
    else
      :ok
    end
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp estimated_credits(fact, account_id) do
    case fact[:estimated_credits] || fact["estimated_credits"] do
      nil ->
        estimate_tokens(fact, account_id)

      explicit ->
        max(explicit, 1)
    end
  end

  defp estimate_tokens(fact, account_id) do
    input = int_field(fact, :input_tokens) || int_field(fact, :estimated_input_tokens)
    output = int_field(fact, :max_output_tokens) || int_field(fact, :max_tokens)

    if is_integer(input) and input >= 0 and is_integer(output) and output >= 0 do
      {pricing_provider, pricing_sku, _vendor} =
        BillingCore.Pricing.llm_identity(catalog_id(fact), provider(fact), sku(fact))

      BillingCore.FeeControl.estimate_list_credits(
        %{
          billing_account_id: account_id,
          provider: pricing_provider,
          sku: pricing_sku,
          resource_kind: :llm,
          repo: fact[:repo] || fact["repo"],
          sql_runner: fact[:sql_runner] || fact["sql_runner"],
          catalog: fact[:catalog] || fact["catalog"],
          at: fact[:at] || fact["at"]
        },
        [
          %{component: :input, meter_unit: :token, quantity: input},
          %{component: :output, meter_unit: :token, quantity: output}
        ]
      )
    else
      1
    end
  end

  @doc """
  The hosted model allowance check of `before_llm_call/1` without the fee
  check: for a platform key that serves a platform Router's request in
  `record` billing (`SalixAgent.LLMMetering.platform_model_admit/1`).
  As in `before_llm_call/1`, a call without a billing account is not
  checked: the entry that dispatches it supplies the account.
  """
  def admit_model(fact) when is_map(fact) do
    account_id = billing_account_id(fact)

    if present?(account_id),
      do: admit_hosted_model(fact, account_id),
      else: :ok
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc """
  Verifies that an LLM route `(provider, sku)` has complete active token
  pricing coverage before dispatch. Fails closed on missing pricing
  (`"pricing_unavailable"`) or lookup failure (`"pricing_lookup_unavailable"`).
  """
  @spec check_route_pricing(map()) :: :ok | {:error, {:billing_unavailable, map()}}
  def check_route_pricing(route) when is_map(route) do
    {route_provider, route_sku, _vendor} =
      BillingCore.Pricing.llm_identity(catalog_id(route), provider(route), sku(route))

    opts =
      []
      |> maybe_put_route_opt(:repo, route)
      |> maybe_put_route_opt(:sql_runner, route)
      |> maybe_put_route_opt(:catalog, route)
      |> maybe_put_route_opt(:at, route)
      |> maybe_put_route_opt(:model_meta, route)
      |> maybe_put_route_opt(:cache, route)
      |> maybe_put_route_opt(:cache_ttl_ms, route)

    case BillingCore.PricingCoverage.check_llm_route(route_provider, route_sku, opts) do
      {:ok, %{complete?: true}} ->
        :ok

      {:ok, %{complete?: false, missing_components: missing}} ->
        {:error, {:billing_unavailable, pricing_denial(route, "pricing_unavailable", missing)}}

      {:error, :pricing_lookup_unavailable} ->
        {:error, {:billing_unavailable, pricing_denial(route, "pricing_lookup_unavailable", nil)}}
    end
  rescue
    _exception ->
      {:error, {:billing_unavailable, pricing_denial(route, "pricing_lookup_unavailable", nil)}}
  catch
    _kind, _reason ->
      {:error, {:billing_unavailable, pricing_denial(route, "pricing_lookup_unavailable", nil)}}
  end

  defp skip_pricing_check?(fact, decision) do
    settlement(fact) == "record" or
      Map.get(decision, :reason) == "allowed_unlimited" or
      fact[:platform_route] == true or
      fact["platform_route"] == true or
      (fact[:model_purpose] || fact["model_purpose"]) in [
        :decision,
        "decision",
        :billing_probe,
        "billing_probe"
      ] or
      sku(fact) in ["llm-call", "runtime-minimum"] or
      (provider(fact) == "runtime" and sku(fact) == "llm")
  end

  defp pricing_denial(route, reason, missing) do
    base = %{
      allowed?: false,
      reason: reason,
      billing_account_id: billing_account_id(route),
      resource_kind: :llm,
      provider: provider(route),
      sku: sku(route),
      settlement: settlement(route)
    }

    if is_list(missing) and missing != [] do
      Map.put(base, :missing_components, missing)
    else
      base
    end
  end

  defp maybe_put_route_opt(opts, key, route) do
    case Map.fetch(route, key) do
      {:ok, value} when not is_nil(value) ->
        Keyword.put(opts, key, value)

      _ ->
        case Map.fetch(route, Atom.to_string(key)) do
          {:ok, value} when not is_nil(value) -> Keyword.put(opts, key, value)
          _ -> opts
        end
    end
  end

  @doc """
  Queues the charge of a finished call.

  The queue refuses a charge when it is full or it stops. A call on the
  `external_api` channel is then charged before this returns: nothing else
  keeps its usage. The `source_key` makes a second delivery free.
  """
  def after_llm_call(fact) when is_map(fact) do
    row = usage_row(fact)

    entry =
      if sink(fact) == SalixAnalytics.TypedSinkWorker do
        _ = enqueue_analytics(row, fact)
        %{row: row, fact: delivery_fact(fact), analytics_dispatched: true}
      else
        %{row: row, fact: delivery_fact(fact)}
      end

    case SalixAnalytics.TypedSinkWorker.enqueue([entry],
           server: BillingCore.Metering.LLMUsageWorker
         ) do
      {:error, reason} when reason in [:queue_full, :unavailable] ->
        if entry.fact.channel == "external_api", do: deliver_now(entry), else: {:error, reason}

      result ->
        result
    end
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp deliver_now(%{analytics_dispatched: true, fact: fact}), do: deliver_charge(fact)
  defp deliver_now(%{row: row, fact: fact}), do: deliver(row, fact)

  @doc false
  def usage_row(fact), do: SalixAnalytics.LLMCallEvent.build(row_attrs(fact))

  @doc false
  def deliver(row, fact) do
    result = charge(fact)
    _ = emit_analytics(row, fact)
    result
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc false
  def deliver_charge(fact) do
    charge(fact)
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp enqueue_analytics(row, fact) do
    case SalixAnalytics.TypedSinkWorker.enqueue([row]) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "llm metering analytics enqueue failed source_key=#{inspect(source_key(fact))} reason=#{inspect(reason)}"
        )

        emit_analytics_failure_telemetry(fact)
        :ok
    end
  rescue
    exception ->
      Logger.warning(
        "llm metering analytics enqueue raised source_key=#{inspect(source_key(fact))} error=#{inspect(exception.__struct__)}"
      )

      emit_analytics_failure_telemetry(fact)
      :ok
  catch
    kind, reason ->
      Logger.warning(
        "llm metering analytics enqueue exited source_key=#{inspect(source_key(fact))} kind=#{inspect(kind)} reason=#{inspect(reason)}"
      )

      emit_analytics_failure_telemetry(fact)
      :ok
  end

  defp emit_analytics(row, fact) do
    case sink(fact) do
      false ->
        :ok

      nil ->
        :ok

      SalixAnalytics.TypedSinkWorker ->
        enqueue_analytics(row, fact)

      sink_mod ->
        case sink_mod.insert([row]) do
          {:ok, _} ->
            :ok

          other ->
            Logger.warning(
              "llm metering analytics write failed source_key=#{inspect(source_key(fact))} reason=#{inspect(other)}"
            )

            emit_analytics_failure_telemetry(fact)
            :ok
        end
    end
  rescue
    exception ->
      Logger.warning(
        "llm metering analytics write raised source_key=#{inspect(source_key(fact))} error=#{inspect(exception.__struct__)}"
      )

      emit_analytics_failure_telemetry(fact)
      :ok
  catch
    kind, reason ->
      Logger.warning(
        "llm metering analytics write exited source_key=#{inspect(source_key(fact))} kind=#{inspect(kind)} reason=#{inspect(reason)}"
      )

      emit_analytics_failure_telemetry(fact)
      :ok
  end

  defp emit_analytics_failure_telemetry(fact) do
    SystemsRuntime.Telemetry.execute(
      [:billing, :operation, :stop],
      %{duration: 0},
      %{
        surface: normalize_telemetry_surface(surface(fact)),
        operation: "analytics_write",
        provider: "clickhouse",
        outcome: "error"
      }
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp normalize_telemetry_surface(value) when value in ["bridge", "bft", :bridge, :bft],
    do: "bft"

  defp normalize_telemetry_surface(value) when value in ["comma", :comma], do: "comma"
  defp normalize_telemetry_surface(value) when value in ["salix", :salix], do: "salix"
  defp normalize_telemetry_surface(value) when value in ["system", :system], do: "system"
  defp normalize_telemetry_surface(_value), do: "other"

  # Only billing facts enter the queue. Never buffer credentials,
  # provider options, content, runtime modules, or caller process state.
  defp delivery_fact(fact) do
    %{
      billing_account_id: billing_account_id(fact),
      source_key: source_key(fact),
      provider: provider(fact),
      sku: sku(fact),
      catalog_model: catalog_model(fact),
      catalog_id: catalog_id(fact),
      channel: get_nested(fact, :channel),
      metered_at: metered_at(fact),
      usage:
        Map.new(usage_components(fact), fn component ->
          {component.component, component.quantity}
        end),
      surface: surface(fact),
      product_owner_type: product_owner_type(fact),
      product_owner_id: product_owner_id(fact),
      tenant_id: tenant_id(fact),
      group_id: group_id(fact),
      entrypoint: entrypoint(fact),
      actor_type: actor_type(fact),
      tenant_account_pool: tenant_funded?(fact),
      billing_exemption: fact[:billing_exemption],
      settlement: settlement(fact),
      authorized_at: authorized_at(fact),
      binding_version: binding_version(fact),
      bft_user_id: get_nested(fact, :bft_user_id)
    }
    |> Map.update!(:usage, fn usage ->
      %{
        prompt_tokens:
          Map.get(usage, :input, 0) + Map.get(usage, :cache_read, 0) +
            Map.get(usage, :cache_write, 0) + Map.get(usage, :cache_write_1h, 0),
        completion_tokens: Map.get(usage, :output, 0),
        cache_read_input_tokens: Map.get(usage, :cache_read, 0),
        cache_write_input_tokens:
          Map.get(usage, :cache_write, 0) + Map.get(usage, :cache_write_1h, 0),
        cache_write_1h_input_tokens: Map.get(usage, :cache_write_1h, 0)
      }
    end)
  end

  defp charge(fact) do
    account_id = billing_account_id(fact)

    cond do
      fact[:billing_exemption] == "free_router_model" or tenant_funded?(fact) ->
        :ok

      not present?(account_id) ->
        :ok

      usage_components(fact) == [] ->
        :ok

      true ->
        {pricing_provider, pricing_sku, ledger_provider} =
          BillingCore.Pricing.llm_identity(catalog_id(fact), provider(fact), sku(fact))

        BillingCore.RepoCharges.charge_meter_event(%{
          repo: fact[:repo] || fact["repo"],
          sql_runner: fact[:sql_runner] || fact["sql_runner"],
          resource_kind: "llm",
          billing_account_id: account_id,
          source_key: source_key(fact),
          provider: pricing_provider,
          sku: pricing_sku,
          ledger_provider: ledger_provider,
          catalog_model: catalog_model(fact),
          channel: get_nested(fact, :channel),
          metered_at: metered_at(fact),
          meter_components: usage_components(fact),
          owner_snapshot: owner_snapshot(fact),
          surface: surface(fact),
          product_owner_type: product_owner_type(fact),
          product_owner_id: product_owner_id(fact),
          tenant_id: tenant_id(fact),
          group_id: group_id(fact),
          entrypoint: entrypoint(fact),
          actor_type: actor_type(fact),
          settlement: settlement(fact),
          authorized_at: authorized_at(fact),
          binding_version: binding_version(fact),
          bft_user_id: get_nested(fact, :bft_user_id)
        })
    end
  end

  def model_key(provider, sku) do
    {normalize_provider(provider), canonical_openai_model(normalize_text(sku))}
  end

  defp free_router_call?(fact) do
    case SystemsRuntime.get_env(:billing_core, :llm_billing_policy) do
      nil ->
        {:ok, false}

      policy ->
        policy.free_call?(%{
          model_purpose: fact[:model_purpose],
          surface: surface(fact),
          product_owner_type: product_owner_type(fact),
          product_owner_id: product_owner_id(fact),
          billing_account_id: billing_account_id(fact),
          tenant_id: tenant_id(fact),
          salix_agent_id: fact[:salix_agent_id],
          catalog_id: catalog_id(fact),
          provider: provider(fact),
          sku: sku(fact)
        })
    end
  end

  # The hosted model allowance (docs/billing-models.md#hosted-model-allowance)
  # runs before the fee check, through the same policy port. A policy module
  # without `admit_model/1` admits every model. A refused model is a denial; a
  # policy that cannot be read refuses the call and may be retried.
  defp admit_hosted_model(fact, account_id) do
    policy = SystemsRuntime.get_env(:billing_core, :llm_billing_policy)

    if is_atom(policy) and not is_nil(policy) and Code.ensure_loaded?(policy) and
         function_exported?(policy, :admit_model, 1) do
      case policy.admit_model(%{
             billing_account_id: account_id,
             model_purpose: fact[:model_purpose] || fact["model_purpose"],
             provider: provider(fact),
             model: request_model(fact),
             catalog_id: catalog_id(fact),
             settlement: settlement(fact),
             repo: fact[:repo] || fact["repo"],
             sql_runner: fact[:sql_runner] || fact["sql_runner"]
           }) do
        :ok ->
          :ok

        {:error, :model_not_in_plan} ->
          hosted_model_denial(fact, account_id, "model_not_in_plan")

        # Live subscriptions whose policies differ stay so until one ends: a
        # denial, not a failure to retry.
        {:error, :hosted_model_policy_conflict} ->
          hosted_model_denial(fact, account_id, "hosted_model_policy_conflict")

        _ ->
          hosted_model_denial(fact, account_id, "hosted_model_policy_unavailable")
      end
    else
      :ok
    end
  end

  defp catalog_id(fact), do: fact[:catalog_id] || fact["catalog_id"]

  # The catalog model that the route serves, for the grant's credit multiplier
  # (`BillingCore.Entitlements.Policy.credit_multiplier/4`). It is nil when the
  # policy port does not map routes or the route has no catalog model.
  defp catalog_model(fact) do
    policy = SystemsRuntime.get_env(:billing_core, :llm_billing_policy)

    cond do
      is_binary(catalog_id(fact)) ->
        catalog_id(fact)

      is_binary(fact[:catalog_model]) ->
        fact[:catalog_model]

      is_atom(policy) and not is_nil(policy) and Code.ensure_loaded?(policy) and
          function_exported?(policy, :catalog_model, 2) ->
        policy.catalog_model(provider(fact), request_model(fact))

      true ->
        nil
    end
  end

  defp hosted_model_denial(fact, account_id, reason) do
    {:error,
     {:billing_unavailable,
      %{
        allowed?: false,
        reason: reason,
        billing_account_id: account_id,
        resource_kind: :llm,
        provider: provider(fact),
        sku: sku(fact),
        settlement: settlement(fact)
      }}}
  end

  # The model id the request sends, before billing aliases.
  defp request_model(fact) do
    case fact[:model] || fact["model"] || fact[:sku] || fact["sku"] do
      model when is_binary(model) -> String.trim(model)
      _ -> nil
    end
  end

  # The template resolver supplies this scope. Product request bodies cannot set it.
  # A call with a settlement (a platform Router's platform key) is never
  # tenant-funded.
  defp tenant_funded?(fact) do
    organization_call? =
      surface(fact) == "bridge" and
        BillingCore.TeamWorkspacePools.org_account?(billing_account_id(fact))

    is_nil(settlement(fact)) and
      (fact[:tenant_account_pool] == true or fact["tenant_account_pool"] == true or
         ((surface(fact) == "comma" or organization_call?) and
            (fact[:credential_scope] || fact["credential_scope"]) == "tenant"))
  end

  # How a platform Router's platform key settles its call
  # (`BillingCore.FeeControl`): `record` charges 0, `deduct` spends credits,
  # whatever the account's entitlement. Nil: the account's entitlement decides.
  defp settlement(fact) do
    case fact[:settlement] || fact["settlement"] do
      settlement when settlement in ["record", "deduct"] -> settlement
      _ -> nil
    end
  end

  defp charge_status(fact, account_id) do
    cond do
      fact[:billing_exemption] == "free_router_model" -> "free_router_model"
      tenant_funded?(fact) -> "not_billable"
      present?(account_id) -> "unrated"
      true -> "unattributed"
    end
  end

  defp row_attrs(fact) do
    account_id = billing_account_id(fact)

    %{
      source: "salix_agent.llm",
      source_key: source_key(fact),
      entrypoint: entrypoint(fact),
      surface: surface(fact) || "unknown",
      billing_account_id: if(present?(account_id), do: account_id, else: "unattributed"),
      product_owner_type: product_owner_type(fact) || "unknown",
      product_owner_id: product_owner_id(fact) || "unknown",
      tenant_id: tenant_id(fact) || "unknown",
      group_id: group_id(fact) || "unknown",
      actor_type: actor_type(fact),
      provider: provider(fact),
      model: fact[:provider_model] || fact["provider_model"] || fact[:model] || fact["model"],
      sku: sku(fact),
      status: fact[:status] || fact["status"] || "ok",
      charge_status: charge_status(fact, account_id),
      usage: fact[:usage] || fact["usage"] || %{},
      trace_id: fact[:trace_id] || fact["trace_id"],
      request_id: fact[:request_id] || fact["request_id"],
      salix_agent_id:
        fact[:salix_agent_id] || fact["salix_agent_id"] || fact[:agent_id] || fact["agent_id"],
      session_id: fact[:session_id] || fact["session_id"],
      turn_id: fact[:turn_id] || fact["turn_id"],
      round_id: fact[:round_id] || fact["round_id"],
      stale: fact[:stale] || fact["stale"] || false,
      # Empty, not nil, when the call had none: nil marks a call older than them.
      requester: requester(fact) || "",
      model_account_id: fact[:model_account_id] || fact["model_account_id"] || "",
      metered_at: metered_at(fact),
      duration_ms: int_field(fact, :duration_ms),
      started_at: started_at(fact),
      first_token_ms: int_field(fact, :first_token_ms),
      attempts: attempts(fact),
      response_kind: response_kind(fact),
      error_type: error_type(fact),
      http_status: http_status(fact),
      app_revision: fact[:app_revision] || fact["app_revision"],
      quality: quality(fact, account_id)
    }
  end

  defp fee_context(fact) do
    row_attrs(fact)
    |> Map.drop([:requester, :model_account_id])
    |> Map.put(:resource_kind, "llm")
    |> Map.put(:source_key, "fee:llm:#{source_key(fact)}")
  end

  # The person the call was for: the member the billing context names, else
  # the one person the activation answers (an encoded `SalixAgent.Principal`).
  defp requester(fact) do
    case get_nested(fact, :bft_user_id) do
      user when is_binary(user) and user != "" -> "bft_user|" <> user
      _ -> fact[:requester] || fact["requester"]
    end
  end

  defp owner_snapshot(fact) do
    %{
      "billing_account_id" => billing_account_id(fact),
      "surface" => surface(fact),
      "product_owner_type" => product_owner_type(fact),
      "product_owner_id" => product_owner_id(fact),
      "salix_tenant_id" => tenant_id(fact),
      "salix_group_id" => group_id(fact)
    }
  end

  defp usage_components(fact) do
    usage = fact[:usage] || fact["usage"] || %{}
    cache_read = usage_value(usage, "cache_read_input_tokens")
    cache_write = usage_value(usage, "cache_write_input_tokens")
    # One-hour cache writes are part of the writes and have a price of their own.
    cache_write_1h = min(usage_value(usage, "cache_write_1h_input_tokens"), cache_write)
    input = max(usage_value(usage, "prompt_tokens") - cache_read - cache_write, 0)

    [
      {:input, input},
      {:output, usage_value(usage, "completion_tokens")},
      {:cache_read, cache_read},
      {:cache_write, cache_write - cache_write_1h},
      {:cache_write_1h, cache_write_1h}
    ]
    |> Enum.map(fn {component, quantity} ->
      %{component: component, meter_unit: :token, quantity: quantity}
    end)
    |> Enum.reject(&(&1.quantity == 0))
  end

  defp quality(fact, account_id) do
    quality =
      fact[:quality] || fact["quality"] || fact[:quality_flags] || fact["quality_flags"] || []

    if present?(account_id), do: quality, else: Enum.uniq(["billing_owner_missing" | quality])
  end

  defp source_key(fact) do
    fact[:source_key] || fact["source_key"] || fact[:request_id] || fact["request_id"] ||
      hash_source_key(fact)
  end

  defp hash_source_key(fact) do
    source =
      Map.take(fact, [
        :agent_id,
        :session_id,
        :turn_id,
        :round_id,
        :started_at_ms
      ])

    :crypto.hash(:sha256, :erlang.term_to_binary(source))
    |> Base.encode16(case: :lower)
    |> then(&("llm:" <> String.slice(&1, 0, 32)))
  end

  defp provider(fact) do
    explicit =
      fact[:provider] || fact["provider"] ||
        get_in(fact, [:billing_context, :provider]) ||
        get_in(fact, [:billing_context, "provider"]) ||
        get_in(fact, ["billing_context", :provider]) ||
        get_in(fact, ["billing_context", "provider"])

    normalize_provider(explicit) || infer_provider(fact) || "unknown"
  end

  defp infer_provider(fact) do
    base_url = normalize_text(fact[:base_url] || fact["base_url"])
    model = sku(fact)

    cond do
      contains?(base_url, "anthropic") -> "anthropic"
      contains?(base_url, "generativelanguage.googleapis.com") -> "gemini"
      vertex_claude?(base_url, model) -> "anthropic"
      contains?(base_url, "googleapis.com") -> "gemini"
      contains?(base_url, "deepseek") -> "deepseek"
      contains?(base_url, "moonshot") -> "kimi"
      contains?(base_url, "kimi") -> "kimi"
      contains?(base_url, "bigmodel") -> "glm"
      contains?(base_url, "z.ai") -> "glm"
      contains?(base_url, "openai") -> "openai"
      openai_model?(model) -> "openai"
      String.starts_with?(model, "claude-") -> "anthropic"
      String.starts_with?(model, "gemini-") -> "gemini"
      String.starts_with?(model, "deepseek-") -> "deepseek"
      String.starts_with?(model, ["kimi-", "moonshot-"]) -> "kimi"
      String.starts_with?(model, "glm-") -> "glm"
      true -> nil
    end
  end

  defp sku(fact) do
    value = fact[:sku] || fact["sku"] || fact[:model] || fact["model"]

    value
    |> normalize_text()
    |> canonical_openai_model()
    |> Kernel.||("unknown")
  end

  # Keep billed SKUs stable across the official GPT-5.6 family alias and the
  # legacy shorthand accepted by the internal template API. Canonical tier
  # names pass through unchanged; no unsupported bare Terra/Luna aliases are
  # invented here.
  defp canonical_openai_model("5.6-sol"), do: "gpt-5.6-sol"
  defp canonical_openai_model("gpt-5.6"), do: "gpt-5.6-sol"
  defp canonical_openai_model(model), do: model

  defp normalize_provider(value) do
    case normalize_text(value) do
      nil -> nil
      "google" -> "gemini"
      "google-ai" -> "gemini"
      "google_ai" -> "gemini"
      "moonshot" -> "kimi"
      "z.ai" -> "glm"
      "zai" -> "glm"
      "bigmodel" -> "glm"
      provider -> provider
    end
  end

  defp openai_model?(model) when is_binary(model) do
    String.starts_with?(model, ["gpt-", "o1", "o3", "o4", "o5"])
  end

  defp openai_model?(_), do: false

  # Vertex AI also serves Claude: the model, not the host, names its provider.
  defp vertex_claude?(base_url, model),
    do: contains?(base_url, "aiplatform.googleapis.com") and String.starts_with?(model, "claude-")

  defp contains?(nil, _needle), do: false
  defp contains?(value, needle), do: String.contains?(value, needle)

  defp normalize_text(value) when is_binary(value) do
    value = value |> String.trim() |> String.downcase()
    if value == "", do: nil, else: value
  end

  defp normalize_text(_value), do: nil

  defp billing_account_id(fact), do: get_nested(fact, :billing_account_id)
  defp surface(fact), do: get_nested(fact, :surface)
  defp product_owner_type(fact), do: get_nested(fact, :product_owner_type)
  defp product_owner_id(fact), do: get_nested(fact, :product_owner_id)
  defp entrypoint(fact), do: get_nested(fact, :entrypoint) || "llm_call"
  defp actor_type(fact), do: get_nested(fact, :actor_type) || "user"
  defp authorized_at(fact), do: get_nested(fact, :authorized_at)
  defp binding_version(fact), do: get_nested(fact, :binding_version)

  defp tenant_id(fact),
    do:
      fact[:tenant_id] || fact["tenant_id"] || get_nested(fact, :salix_tenant_id) ||
        get_nested(fact, :tenant_id)

  defp group_id(fact),
    do:
      fact[:group_id] || fact["group_id"] || get_nested(fact, :salix_group_id) ||
        get_nested(fact, :group_id)

  defp get_nested(fact, key) do
    string_key = to_string(key)
    context = fact[:billing_context] || fact["billing_context"] || %{}
    fact[key] || fact[string_key] || context[key] || context[string_key]
  end

  defp usage_value(usage, "prompt_tokens"),
    do: usage["prompt_tokens"] || usage[:prompt_tokens] || 0

  defp usage_value(usage, "completion_tokens"),
    do: usage["completion_tokens"] || usage[:completion_tokens] || 0

  defp usage_value(usage, "cache_read_input_tokens"),
    do: usage["cache_read_input_tokens"] || usage[:cache_read_input_tokens] || 0

  defp usage_value(usage, "cache_write_input_tokens"),
    do: usage["cache_write_input_tokens"] || usage[:cache_write_input_tokens] || 0

  defp usage_value(usage, "cache_write_1h_input_tokens"),
    do: usage["cache_write_1h_input_tokens"] || usage[:cache_write_1h_input_tokens] || 0

  defp metered_at(fact) do
    fact[:metered_at] || fact["metered_at"] || fact[:completed_at] || fact["completed_at"] ||
      ms_to_datetime(fact[:completed_at_ms] || fact["completed_at_ms"]) ||
      SystemsClock.utc_now()
  end

  defp started_at(fact) do
    fact[:started_at] || fact["started_at"] ||
      ms_to_datetime(fact[:started_at_ms] || fact["started_at_ms"])
  end

  defp attempts(fact), do: int_field(fact, :attempts) || 1

  defp response_kind(fact) do
    case fact[:response_kind] || fact["response_kind"] do
      nil -> nil
      value -> to_string(value)
    end
  end

  defp error_type(fact) do
    cond do
      present_text?(fact[:error_type] || fact["error_type"]) ->
        to_string(fact[:error_type] || fact["error_type"])

      present_text?(llm_error_value(fact, "category")) ->
        to_string(llm_error_value(fact, "category"))

      (fact[:status] || fact["status"]) == "error" ->
        "unknown"

      true ->
        "none"
    end
  end

  defp http_status(fact),
    do: int_field(fact, :http_status) || int_value(llm_error_value(fact, "status"))

  defp llm_error_value(fact, key) do
    error = fact[:llm_error] || fact["llm_error"] || %{}
    error[key] || error[String.to_atom(key)]
  end

  defp int_field(fact, key), do: int_value(fact[key] || fact[to_string(key)])

  defp int_value(value) when is_integer(value), do: value

  defp int_value(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp int_value(_), do: nil

  defp ms_to_datetime(ms) when is_integer(ms), do: DateTime.from_unix!(ms, :millisecond)

  defp ms_to_datetime(ms) when is_binary(ms) do
    case Integer.parse(ms) do
      {int, ""} -> ms_to_datetime(int)
      _ -> nil
    end
  end

  defp ms_to_datetime(_), do: nil

  defp sink(%{typed_sink: false}), do: nil
  defp sink(%{"typed_sink" => false}), do: nil

  defp sink(fact) do
    fact[:typed_sink] || fact["typed_sink"] ||
      SystemsRuntime.get_env(:billing_core, :llm_typed_sink, SalixAnalytics.TypedSinkWorker)
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
  defp present_text?(value), do: is_binary(value) and String.trim(value) != ""
end
