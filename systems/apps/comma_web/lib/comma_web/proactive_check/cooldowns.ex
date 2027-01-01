defmodule CommaWeb.ProactiveCheck.Cooldowns do
  @moduledoc """
  Billing and provider cooldown tracking, Oban job metadata updates, batch
  error ranking, and snooze/retry backoff calculations for
  `CommaWeb.ProactiveCheck`.
  """

  require Logger
  import Ecto.Query, only: [from: 2]

  alias Comma.{MemberSourceItems, Repo}
  alias Comma.Data.RecommendationProfile

  alias CommaWeb.{
    ProactiveModel,
    ProactiveSourceError,
    RecommendationRenderer,
    RecommendationRuntime
  }

  alias SalixAgent.AccountPool

  # Worker name stored in `oban_jobs.worker`. Always refers to the Oban worker
  # `CommaWeb.ProactiveCheck`, never `__MODULE__`.
  @proactive_check_worker "CommaWeb.ProactiveCheck"
  @member_portrait_worker "CommaWeb.MemberPortrait"

  @failure_backoff_ms 15 * 60 * 1000
  @failure_backoff_max_ms 6 * 60 * 60 * 1000
  @provider_snooze_min_s 15 * 60
  @provider_snooze_default_s 60 * 60
  @provider_snooze_max_s 6 * 60 * 60
  @max_provider_snoozes 6
  # Stepped cooldown after consecutive billing-denied cancels (`:insufficient_credits`
  # or denied billing status): 2h -> 6h -> 20h. The cap stays strictly below
  # Comma.Oban's 86_400s Pruner max_age (4h margin) so the latest cancelled job
  # carrying `meta["billing_streak"]` survives until the next probe.
  # Provider/model failure cancels or discards keep a flat 2h cooldown.
  @billing_cooldown_short_s 2 * 60 * 60
  @billing_cooldown_medium_s 6 * 60 * 60
  @billing_cooldown_long_s 20 * 60 * 60
  @cooldown_lookback_s 24 * 60 * 60
  @billing_cooldown_scan_limit 50
  @billing_streak_cap 100
  @provider_cancel_cooldown_s 2 * 60 * 60
  @execution_lock_ttl_ms 195_000
  @subscription_fallback_reasons ~w(
    subscription_authentication_required
    subscription_quota_exhausted
    quota_exhausted
    subscription_accounts_unavailable
    subscription_accounts_cooling
    subscription_refresh_unavailable
    subscription_rate_limited
    model_unavailable
  )
  @provider_cancel_resume_clear %{
    "provider_cancel_reason" => nil,
    "provider_cancel_model" => nil,
    "provider_cancel_at_ms" => nil,
    "provider_since_ms" => nil,
    "provider_primary_reason" => nil
  }

  @doc false
  def billing_cooldown_active?(profile_id, now \\ SystemsClock.utc_now())
      when is_binary(profile_id),
      do: billing_cooldown_remaining_s(profile_id, now) > 0

  @doc false
  def billing_cooldown_remaining_s(profile_id, now \\ SystemsClock.utc_now())
      when is_binary(profile_id) and is_struct(now, DateTime) do
    case billing_cooldown_state(profile_id, now) do
      %{remaining_s: remaining_s} -> remaining_s
      :none -> 0
    end
  end

  @doc false
  def billing_cooldown_state(profile_id, now \\ SystemsClock.utc_now())
      when is_binary(profile_id) and is_struct(now, DateTime) do
    cutoff = DateTime.add(now, -@cooldown_lookback_s, :second)
    cutoff_ms = DateTime.to_unix(cutoff, :millisecond)

    rows =
      from(j in Oban.Job,
        where:
          j.worker in [@proactive_check_worker, @member_portrait_worker] and
            fragment("? @> ?", j.args, ^%{"profile_id" => profile_id}) and
            ((j.state == "cancelled" and not is_nil(j.cancelled_at) and j.cancelled_at >= ^cutoff and
                fragment("cardinality(?) > 0", j.errors)) or
               (j.state == "executing" and
                  fragment(
                    "(CASE WHEN (?->>'billing_denied_at_ms') ~ '^[0-9]{1,15}$' THEN (?->>'billing_denied_at_ms')::bigint ELSE 0 END) >= ? AND ((?->>'billing_denied_attempt') IS NULL OR (CASE WHEN (?->>'billing_denied_attempt') ~ '^[0-9]{1,9}$' THEN (?->>'billing_denied_attempt')::int ELSE -1 END) = ?)",
                    j.meta,
                    j.meta,
                    ^cutoff_ms,
                    j.meta,
                    j.meta,
                    j.meta,
                    j.attempt
                  )) or
               (j.state == "completed" and not is_nil(j.completed_at) and
                  j.completed_at >= ^cutoff and
                  ((j.worker == @proactive_check_worker and
                      fragment(
                        "coalesce(?->>'billing_cooldown_skipped', 'false') != 'true'",
                        j.meta
                      )) or
                     (j.worker == @member_portrait_worker and j.attempt > 0 and
                        fragment(
                          "coalesce(?->>'billing_verified', 'false') = 'true' AND (CASE WHEN (?->>'billing_verified_attempt') ~ '^[0-9]{1,9}$' THEN (?->>'billing_verified_attempt')::int ELSE -1 END) = ?",
                          j.meta,
                          j.meta,
                          j.meta,
                          j.attempt
                        ))))),
        order_by: [
          desc:
            fragment(
              "CASE WHEN ? = 'cancelled' THEN ? WHEN ? = 'executing' THEN to_timestamp(((?->>'billing_denied_at_ms')::bigint) / 1000.0) ELSE ? END",
              j.state,
              j.cancelled_at,
              j.state,
              j.meta,
              j.completed_at
            ),
          desc: j.id
        ],
        limit: @billing_cooldown_scan_limit,
        select: {j.id, j.attempt, j.state, j.cancelled_at, j.errors, j.meta}
      )
      |> Repo.all()

    case Enum.reduce_while(rows, nil, fn
           {_id, _attempt, "completed", _ca, _errors, _meta}, acc ->
             {:halt, acc}

           {id, attempt, "executing", _ca, _errors, meta}, acc ->
             case meta_billing_denied_at(meta) do
               %DateTime{} = denied_at ->
                 {:cont, accumulate_billing_cancel(acc, id, attempt, denied_at, meta)}

               nil ->
                 {:cont, acc}
             end

           {id, attempt, "cancelled", cancelled_at, errors, meta}, acc ->
             if ProactiveSourceError.billing_cancel_errors?(errors) do
               {:cont, accumulate_billing_cancel(acc, id, attempt, cancelled_at, meta)}
             else
               {:cont, acc}
             end
         end) do
      nil ->
        :none

      {denial_id, latest_at, since_at, count, max_meta} ->
        streak = max(count, max_meta)
        duration_s = billing_cooldown_duration_s(streak)
        expires_at = DateTime.add(latest_at, duration_s, :second)
        remaining_s = remaining_seconds(expires_at, now)
        %{streak: streak, remaining_s: remaining_s, denial_id: denial_id, since_at: since_at}
    end
  end

  defp remaining_seconds(expires, now),
    do: max(0, div(DateTime.diff(expires, now, :microsecond) + 999_999, 1_000_000))

  defp accumulate_billing_cancel(nil, id, attempt, at, meta),
    do:
      {"#{id}:#{attempt}", at, cooldown_time(meta["billing_since_ms"], at), 1,
       meta_billing_streak(meta)}

  defp accumulate_billing_cancel(
         {denial_id, latest_at, _since, count, max_meta},
         _id,
         _attempt,
         at,
         meta
       ),
       do:
         {denial_id, latest_at, cooldown_time(meta["billing_since_ms"], at), count + 1,
          max(max_meta, meta_billing_streak(meta))}

  defp meta_billing_denied_at(meta), do: cooldown_time(meta["billing_denied_at_ms"], nil)

  defp meta_billing_streak(%{"billing_streak" => n}) when is_integer(n) and n > 0, do: n
  defp meta_billing_streak(_meta), do: 0

  defp billing_cooldown_duration_s(streak) when is_integer(streak) and streak >= 3,
    do: @billing_cooldown_long_s

  defp billing_cooldown_duration_s(2), do: @billing_cooldown_medium_s
  defp billing_cooldown_duration_s(_streak), do: @billing_cooldown_short_s

  @doc false
  def billing_recovered?(workspace), do: billing_recovery(workspace) == :ok

  @doc false
  def billing_recovery(workspace) when is_map(workspace) do
    case resolve_router_choice_and_llm(workspace) do
      {:ok, %{"kind" => "catalog", "platform" => true}, llm_opts} ->
        platform_billing_recovery(workspace, {:ok, llm_opts})

      {:ok, %{"kind" => "catalog"} = model, llm_opts} ->
        catalog_billing_recovery(workspace, model, llm_opts)

      {:ok, _model, llm_opts} ->
        if SalixAgent.LLMMetering.tenant_funded_route?(llm_opts) do
          :ok
        else
          platform_billing_recovery(workspace, {:ok, llm_opts})
        end

      :error ->
        platform_billing_recovery(workspace, :error)
    end
  rescue
    exception -> {:error, {:billing_check_unavailable, exception.__struct__}}
  catch
    :exit, _ -> {:error, {:billing_check_unavailable, :exit}}
  end

  def billing_recovery(_workspace), do: {:error, :workspace_unavailable}

  defp resolve_router_choice_and_llm(workspace) do
    with agent_id when is_binary(agent_id) and agent_id != "" <- workspace["router_agent_id"],
         tenant_id when is_binary(tenant_id) and tenant_id != "" <- workspace["salix_tenant_id"],
         {:ok, model} <- RecommendationRuntime.model(agent_id),
         {:ok, llm_opts} <- SalixAgent.ModelChoice.resolve_llm(model, tenant_id) do
      {:ok, model, llm_opts}
    else
      _ -> :error
    end
  end

  defp catalog_billing_recovery(workspace, model, _llm_opts) do
    tenant_id = workspace["salix_tenant_id"]
    pool_connected? = is_binary(tenant_id) and AccountPool.connection(tenant_id) == :ok

    cond do
      pool_connected? and AccountPool.choice_dispatchable?(tenant_id, model) ->
        :ok

      ProactiveModel.fallback_eligible?(workspace, model) ->
        if pool_connected? and
             AccountPool.fallback_subscription_model(tenant_id, [model["model"]]) != :none do
          :ok
        else
          case ProactiveModel.free_router_candidate(workspace) do
            {:ok, free_choice} ->
              if free_router_admitted?(workspace, free_choice) do
                :ok
              else
                {:error, {:provider_unavailable, "subscription_accounts_unavailable", nil}}
              end

            :none ->
              {:error, {:provider_unavailable, "subscription_accounts_unavailable", nil}}
          end
        end

      true ->
        {:error, {:provider_unavailable, "subscription_accounts_unavailable", nil}}
    end
  end

  @doc false
  def free_router_admitted?(workspace, free_choice)
      when is_map(workspace) and is_map(free_choice) do
    {_require?, clean_choice} = ProactiveModel.unwrap_free_router_fallback(free_choice)

    with group_id when is_binary(group_id) and group_id != "" <-
           workspace["default_group_id"] || workspace["salix_group_id"],
         tenant_id when is_binary(tenant_id) and tenant_id != "" <- workspace["salix_tenant_id"],
         {:ok, llm_opts} <- SalixAgent.ModelChoice.resolve_llm(clean_choice, tenant_id),
         {:ok, group} <- SalixAgent.GroupContext.get(group_id, tenant_id),
         true <- group["project_kind"] != "privacy",
         %{} = raw_billing <- group["billing_owner"],
         billing = RecommendationRenderer.ensure_billing_tenant_id(raw_billing, tenant_id),
         account_id when is_binary(account_id) and account_id != "" <-
           billing["billing_account_id"] || billing[:billing_account_id] do
      base_fact = %{
        request_id: "req-" <> Base.encode16(SystemsRuntime.Proc.random_bytes(16), case: :lower),
        billing_account_id: account_id,
        billing_context: billing,
        entrypoint: "proactive_billing_recheck",
        actor_type: "system",
        estimated_credits: 1,
        salix_agent_id: workspace["router_agent_id"],
        session_id: workspace["id"],
        model_purpose: :proactive,
        credential_scope: "platform",
        tenant_account_pool: false,
        platform_route: AccountPool.platform_route?(llm_opts),
        catalog_model: llm_opts["catalog_model"] || llm_opts[:catalog_model]
      }

      case extract_provider_sku(llm_opts) do
        {:ok, provider, sku} ->
          fact = Map.merge(base_fact, %{provider: provider, sku: sku, model: sku})

          case SalixAgent.LLMMetering.before_llm_call(fact) do
            {:ok, %{} = decision} ->
              (Map.get(decision, :allowed?) == true or Map.get(decision, "allowed?") == true) and
                (Map.get(decision, :billing_exemption) == "free_router_model" or
                   Map.get(decision, "billing_exemption") == "free_router_model")

            _ ->
              false
          end

        :error ->
          false
      end
    else
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def free_router_admitted?(_workspace, _free_choice), do: false

  defp platform_billing_recovery(workspace, llm_result) do
    with group_id when is_binary(group_id) and group_id != "" <- workspace["default_group_id"],
         tenant_id when is_binary(tenant_id) and tenant_id != "" <- workspace["salix_tenant_id"],
         {:ok, group} <- SalixAgent.GroupContext.get(group_id, tenant_id),
         %{} = raw_billing <- group["billing_owner"],
         billing = RecommendationRenderer.ensure_billing_tenant_id(raw_billing, tenant_id),
         account_id when is_binary(account_id) and account_id != "" <-
           billing["billing_account_id"] || billing[:billing_account_id] do
      base_fact = %{
        request_id: "req-" <> Base.encode16(SystemsRuntime.Proc.random_bytes(16), case: :lower),
        billing_account_id: account_id,
        billing_context: billing,
        entrypoint: "proactive_billing_recheck",
        actor_type: "system",
        estimated_credits: 1,
        salix_agent_id: workspace["router_agent_id"],
        session_id: workspace["id"]
      }

      case llm_result do
        {:ok, llm_opts} when is_map(llm_opts) ->
          if AccountPool.platform_route?(llm_opts) and
               not AccountPool.platform_only_route?(llm_opts) do
            platform_router_billing_recovery(tenant_id, llm_opts, base_fact)
          else
            standard_platform_billing_recovery(llm_opts, base_fact)
          end

        _ ->
          probe_billing_recovery(base_fact)
      end
    else
      {:error, reason} -> {:error, {:billing_context_unavailable, reason}}
      _ -> {:error, :billing_owner_missing}
    end
  end

  defp platform_router_billing_recovery(tenant_id, llm_opts, base_fact) do
    case extract_catalog_model(llm_opts) do
      {:ok, catalog_model} ->
        serving_model = platform_serving_model(llm_opts, catalog_model)

        case SalixAgent.PlatformRouter.serving(tenant_id, serving_model) do
          %{"billing" => billing_mode} = serving when billing_mode in ["record", "deduct"] ->
            fact =
              Map.merge(base_fact, %{
                model_purpose: :proactive,
                provider: SalixAgent.LLMProvider.provider(llm_opts),
                sku: catalog_model,
                model: catalog_model
              })

            admission = SalixAgent.LLMMetering.platform_admit_fun(fact).(billing_mode)
            result = if admission == :ok, do: :ok, else: billing_admission(admission)

            if result == :ok or
                 AccountPool.dispatchable_catalog?(
                   tenant_id,
                   catalog_model,
                   serving["allow_paid"] == true
                 ) do
              :ok
            else
              result
            end

          _ ->
            if AccountPool.choice_dispatchable?(tenant_id, %{
                 "kind" => "catalog",
                 "model" => catalog_model,
                 "allow_paid" => (llm_opts["allow_paid"] || llm_opts[:allow_paid]) == true,
                 "profile_id" => llm_opts["profile_id"] || llm_opts[:profile_id]
               }) do
              :ok
            else
              {:error, {:provider_unavailable, "platform_model_unavailable", nil}}
            end
        end

      :error ->
        probe_billing_recovery(base_fact)
    end
  end

  defp extract_catalog_model(llm_opts) do
    model =
      llm_opts["catalog_model"] || llm_opts[:catalog_model] || llm_opts["model"] ||
        llm_opts[:model]

    if is_binary(model) and String.trim(model) != "", do: {:ok, model}, else: :error
  end

  defp standard_platform_billing_recovery(llm_opts, base_fact) do
    case extract_provider_sku(llm_opts) do
      {:ok, provider, sku} ->
        billing_admission(
          SalixAgent.LLMMetering.before_llm_call(
            Map.merge(base_fact, %{
              model_purpose: :proactive,
              provider: provider,
              sku: sku
            })
          )
        )

      :error ->
        probe_billing_recovery(base_fact)
    end
  end

  defp probe_billing_recovery(base_fact) do
    billing_admission(
      SalixAgent.LLMMetering.before_llm_call(
        Map.merge(base_fact, %{
          model_purpose: :billing_probe,
          provider: "runtime",
          sku: "llm"
        })
      )
    )
  end

  defp extract_provider_sku(llm_opts) do
    with provider when is_binary(provider) and provider != "" <-
           SalixAgent.LLMProvider.provider(llm_opts),
         sku when is_binary(sku) <- llm_opts["model"] || llm_opts[:model],
         true <- String.trim(sku) != "" do
      {:ok, provider, sku}
    else
      _ -> :error
    end
  end

  defp platform_serving_model(llm_opts, sku) do
    model = llm_opts["catalog_model"] || llm_opts[:catalog_model] || sku
    override_from = llm_opts["platform_override_from"] || llm_opts[:platform_override_from]

    if model == SalixAgent.VoiceCuaModel.model_id() and is_binary(override_from),
      do: override_from,
      else: model
  end

  defp billing_admission({:ok, %{allowed?: true}}), do: :ok

  defp billing_admission({:error, {:billing_unavailable, decision}}),
    do: billing_refusal(decision)

  defp billing_admission({:error, %{} = decision}), do: billing_refusal(decision)
  defp billing_admission({:ok, %{allowed?: false} = decision}), do: billing_refusal(decision)

  defp billing_admission({:error, {module, _}}) when is_atom(module),
    do: {:error, {:billing_check_unavailable, module}}

  defp billing_admission({:error, reason}) when is_atom(reason),
    do: {:error, {:billing_check_unavailable, reason}}

  defp billing_admission(_), do: {:error, {:billing_unavailable, "fee_control_error"}}

  defp billing_refusal(%{} = decision),
    do:
      decision
      |> SalixAgent.BillingAvailability.error()
      |> Map.fetch!("reason")
      |> billing_refusal()

  defp billing_refusal(reason) when reason in [:insufficient_credits, "insufficient_credits"],
    do: {:error, :insufficient_credits}

  defp billing_refusal(reason) when is_binary(reason),
    do: {:error, {:billing_unavailable, reason}}

  defp billing_refusal(_), do: {:error, {:billing_unavailable, "fee_control_error"}}

  @doc false
  def provider_cooldown_active?(profile_id, now \\ SystemsClock.utc_now())
      when is_binary(profile_id),
      do: provider_cooldown_state(profile_id, now) != :none

  @doc false
  def provider_cooldown_state(profile_id, now \\ SystemsClock.utc_now())
      when is_binary(profile_id) and is_struct(now, DateTime) do
    provider_history(profile_id, now).active
  end

  # Keep expired failures for the next probe without extending the enqueue gate.
  @doc false
  def provider_history(profile_id, now) do
    cutoff = DateTime.add(now, -@cooldown_lookback_s, :second)
    active_from = DateTime.add(now, -@provider_cancel_cooldown_s, :second)

    rows =
      from(j in Oban.Job,
        where:
          j.worker == @proactive_check_worker and
            fragment("? @> ?", j.args, ^%{"profile_id" => profile_id}) and
            ((j.state == "cancelled" and not is_nil(j.cancelled_at) and j.cancelled_at >= ^cutoff) or
               (j.state == "discarded" and not is_nil(j.discarded_at) and
                  j.discarded_at >= ^cutoff) or
               (j.state == "scheduled" and not is_nil(j.scheduled_at) and j.scheduled_at > ^now and
                  fragment("(?->>'provider_cancel_reason') IS NOT NULL", j.meta)) or
               (j.state == "completed" and not is_nil(j.completed_at) and
                  j.completed_at >= ^cutoff and
                  fragment(
                    "coalesce(?->>'billing_cooldown_skipped', 'false') != 'true' AND coalesce(?->>'provider_cooldown_skipped', 'false') != 'true'",
                    j.meta,
                    j.meta
                  ))),
        order_by: [
          desc:
            fragment(
              "CASE WHEN ? = 'cancelled' THEN ? WHEN ? = 'discarded' THEN ? WHEN ? = 'scheduled' THEN (CASE WHEN (?->>'provider_cancel_at_ms') ~ '^[0-9]{1,15}$' THEN to_timestamp(((?->>'provider_cancel_at_ms')::bigint) / 1000.0) ELSE ? END) ELSE ? END",
              j.state,
              j.cancelled_at,
              j.state,
              j.discarded_at,
              j.state,
              j.meta,
              j.meta,
              j.inserted_at,
              j.completed_at
            ),
          desc: j.id
        ],
        limit: 20,
        select: %{
          job_id: j.id,
          state: j.state,
          meta: j.meta,
          errors: j.errors,
          at: coalesce(j.cancelled_at, coalesce(j.discarded_at, j.inserted_at)),
          scheduled_at: j.scheduled_at,
          completed_at: j.completed_at
        }
      )
      |> Repo.all()

    {recent, completed} = Enum.split_while(rows, &(&1.state != "completed"))
    reset_at = get_in(List.first(completed), [:completed_at])

    failures =
      for row <- recent,
          is_binary(row.meta["provider_cancel_reason"]) or
            (row.state != "scheduled" and ProactiveSourceError.provider_cancel_errors?(row.errors)) do
        if row.state == "scheduled",
          do: %{row | at: cooldown_time(row.meta["provider_cancel_at_ms"], row.at || now)},
          else: row
      end

    since =
      failures
      |> Enum.flat_map(&[&1.at, cooldown_time(&1.meta["provider_since_ms"], nil)])
      |> earliest_since(reset_at)

    latest =
      Enum.find(
        failures,
        &(&1.state == "scheduled" or DateTime.compare(&1.at, active_from) != :lt)
      )

    active =
      if latest do
        expires =
          if latest.state == "scheduled",
            do: latest.scheduled_at,
            else: DateTime.add(latest.at, @provider_cancel_cooldown_s, :second)

        latest
        |> Map.drop([:scheduled_at, :completed_at])
        |> Map.merge(%{
          since_at: since || latest.at,
          remaining_s: remaining_seconds(expires, now)
        })
      else
        :none
      end

    %{active: active, since_at: since, reset_at: reset_at}
  end

  defp earliest_since(times, reset_at) do
    times
    |> Enum.filter(&(&1 && (is_nil(reset_at) or DateTime.compare(&1, reset_at) == :gt)))
    |> Enum.min(DateTime, fn -> nil end)
  end

  defp cooldown_time(ms, fallback) do
    with true <- is_integer(ms) and ms >= 0,
         {:ok, time} <- DateTime.from_unix(ms, :millisecond) do
      time
    else
      _ -> fallback
    end
  end

  def proactive_health(workspace, profile_id, now \\ SystemsClock.utc_now()) do
    with %{remaining_s: seconds} = billing when seconds > 0 <-
           billing_cooldown_state(profile_id, now),
         {:error, reason} <- billing_recovery(workspace) do
      cond do
        match?({:provider_unavailable, _, _}, reason) or
            reason_code(reason) in ~w(model_not_in_plan hosted_model_policy_conflict pricing_unavailable) ->
          stalled("provider", reason_code(reason), billing, now)

        ProactiveSourceError.billing_cooldown_denial?(reason) ->
          stalled("billing", reason_code(reason), billing, now)

        true ->
          stalled("billing", "insufficient_credits", billing, now)
      end
    else
      _ ->
        with %{} = state <- provider_cooldown_state(profile_id, now),
             false <- provider_recovered?(workspace, state) do
          stalled(
            "provider",
            state.meta["provider_cancel_reason"] || "provider_unavailable",
            state,
            now
          )
        else
          _ -> %{"status" => "ok"}
        end
    end
  catch
    kind, _ ->
      Logger.warning("proactive health lookup failed (#{kind})")
      %{"status" => "unknown"}
  end

  defp stalled(kind, reason, state, now) do
    %{
      "status" => "stalled",
      "kind" => kind,
      "reason" => reason,
      "since_at" => DateTime.to_iso8601(state.since_at),
      "stalled_seconds" => max(0, DateTime.diff(now, state.since_at, :second)),
      "remaining_s" => state.remaining_s
    }
  end

  @doc false
  def provider_recovered?(workspace, state) when is_map(workspace) and is_map(state) do
    with agent_id when is_binary(agent_id) and agent_id != "" <- workspace["router_agent_id"],
         tenant_id when is_binary(tenant_id) and tenant_id != "" <- workspace["salix_tenant_id"],
         {:ok, current_model} <- RecommendationRuntime.model(agent_id) do
      failed_model = get_in(state, [:meta, "provider_cancel_model"])
      cancel_reason = get_in(state, [:meta, "provider_cancel_reason"])
      primary_reason = get_in(state, [:meta, "provider_primary_reason"])
      failed_fallback_model = get_in(state, [:meta, "provider_failed_fallback_model"])
      current_id = model_choice_identifier(current_model)

      switched? =
        is_binary(failed_model) and failed_model != "" and is_binary(current_id) and
          current_id != failed_model

      is_catalog? =
        match?(%{"kind" => "catalog", "model" => m} when is_binary(m), current_model)

      recoverable_reason? =
        is_nil(cancel_reason) or
          recoverable_subscription_reason?(cancel_reason) or
          recoverable_subscription_reason?(primary_reason)

      cond do
        switched? and is_catalog? ->
          if current_model["platform"] == true do
            true
          else
            catalog_or_fallback_ready?(workspace, tenant_id, current_model)
          end

        switched? ->
          true

        is_catalog? and recoverable_reason? and
            not pinned_api_key_choice?(tenant_id, current_model) ->
          subscription_or_fallback_ready?(
            workspace,
            tenant_id,
            current_model,
            failed_fallback_model
          )

        true ->
          false
      end
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def provider_recovered?(_workspace, _state), do: false

  @doc false
  def provider_recovered_for_profile?(profile_id, state) do
    with %RecommendationProfile{} = profile <- Repo.get(RecommendationProfile, profile_id),
         {:ok, %{"status" => "active"} = user} <- Comma.Accounts.get_user(profile.user_id),
         {:ok, workspace} <-
           Comma.Workspaces.authorize_capability(
             user,
             %{},
             profile.workspace_id,
             :personal_recommendations
           ),
         true <- workspace["owner_user_id"] == profile.user_id do
      provider_recovered?(workspace, state)
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp catalog_or_fallback_ready?(workspace, tenant_id, current_model) do
    subscription_or_fallback_ready?(workspace, tenant_id, current_model, nil)
  end

  defp subscription_or_fallback_ready?(workspace, tenant_id, current_model, failed_fallback_model) do
    model_id = current_model["model"]
    pool_connected? = AccountPool.connection(tenant_id) == :ok

    exclude =
      [model_id, failed_fallback_model]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    cond do
      pool_connected? and AccountPool.choice_dispatchable?(tenant_id, current_model) ->
        true

      ProactiveModel.fallback_eligible?(workspace, current_model) ->
        exclude_catalog = ProactiveModel.exclude_catalog_models(exclude)

        cond do
          pool_connected? and
              AccountPool.fallback_subscription_model(tenant_id, exclude_catalog) != :none ->
            true

          true ->
            case ProactiveModel.free_router_candidate(workspace) do
              {:ok, free_choice} ->
                not ProactiveModel.free_router_excluded?(free_choice, exclude) and
                  free_router_admitted?(workspace, free_choice)

              :none ->
                false
            end
        end

      true ->
        false
    end
  end

  defp pinned_api_key_choice?(tenant_id, %{"profile_id" => pin})
       when is_binary(pin) and pin != "",
       do: AccountPool.key_profile?(tenant_id, pin)

  defp pinned_api_key_choice?(_tenant_id, _choice), do: false

  defp recoverable_subscription_reason?(reason_code)
       when reason_code in @subscription_fallback_reasons,
       do: true

  defp recoverable_subscription_reason?(_reason_code), do: false

  @doc false
  def fallback_eligible_choice?(%{"kind" => "catalog", "model" => model_id} = choice)
      when is_binary(model_id) and model_id != "" do
    is_nil(choice["profile_id"]) and choice["platform"] != true
  end

  def fallback_eligible_choice?(_choice), do: false

  @doc false
  def model_choice_identifier(%{"kind" => "catalog", "model" => model_id} = choice)
      when is_binary(model_id) and model_id != "" do
    base = "catalog:" <> model_id
    platform = if choice["platform"] == true, do: ":platform", else: ""
    paid = if choice["allow_paid"] == true, do: ":paid", else: ""

    case choice["profile_id"] do
      pin when is_binary(pin) and pin != "" -> base <> platform <> ":pin:" <> pin
      _ -> base <> platform <> paid
    end
  end

  def model_choice_identifier(%{"kind" => "platform", "tier" => tier, "model" => model_id})
      when is_binary(tier) and is_binary(model_id),
      do: "platform:" <> tier <> ":" <> model_id

  def model_choice_identifier(%{"kind" => "platform", "tier" => tier}) when is_binary(tier),
    do: "platform:" <> tier

  def model_choice_identifier(%{"kind" => "runtime", "provider" => p, "model" => m})
      when is_binary(p) and is_binary(m),
      do: "runtime:" <> p <> ":" <> m

  def model_choice_identifier(_choice), do: nil

  @doc false
  def subscription_fallback_reason?({:provider_unavailable, reason, _retry_after_ms})
      when reason in @subscription_fallback_reasons,
      do: true

  def subscription_fallback_reason?(_reason), do: false

  @doc false
  def provider_cooldown_snooze_reason?(reason, primary_reason \\ nil) do
    subscription_fallback_reason?(reason) or
      (is_binary(primary_reason) and primary_reason != "")
  end

  @doc false
  def resume_provider_snoozed_normal(profile_id, now, target_at) do
    args = %{"profile_id" => profile_id}
    next_state = if DateTime.compare(target_at, now) == :gt, do: "scheduled", else: "available"

    case from(j in Oban.Job,
           where:
             j.queue == "comma_external" and
               j.worker == @proactive_check_worker and
               j.state == "scheduled" and
               j.args == ^args and
               j.scheduled_at > ^target_at and
               fragment("(?->>'provider_cancel_reason') IS NOT NULL", j.meta),
           select: j,
           update: [
             set: [
               state: ^next_state,
               scheduled_at: ^target_at,
               meta:
                 fragment(
                   "coalesce(?, '{}'::jsonb) || ?::jsonb",
                   j.meta,
                   ^@provider_cancel_resume_clear
                 )
             ]
           ]
         )
         |> Repo.update_all([]) do
      {count, [resumed | _]} when count > 0 ->
        {:ok, resumed}

      _ ->
        :none
    end
  end

  @doc false
  def future_scheduled_normal_job?(profile_id, now)
      when is_binary(profile_id) and is_struct(now, DateTime) do
    args = %{"profile_id" => profile_id}

    from(j in Oban.Job,
      where:
        j.queue == "comma_external" and
          j.worker == @proactive_check_worker and
          j.state == "scheduled" and
          j.args == ^args and
          j.scheduled_at > ^now
    )
    |> Repo.exists?()
  end

  @doc false
  def split_choice_info(%{router_choice: r, failing_choice: f, primary_reason: p}),
    do: {r, f, p}

  def split_choice_info(%{router_choice: r, failing_choice: f}), do: {r, f, nil}
  def split_choice_info(choice), do: {choice, choice, nil}

  @doc false
  def reason_code({:provider_unavailable, code, _}) when is_binary(code), do: code
  def reason_code(:insufficient_credits), do: "insufficient_credits"
  def reason_code({:billing_unavailable, code}) when is_binary(code), do: code

  def reason_code({:billing_unavailable, %{} = decision}),
    do: SalixAgent.BillingAvailability.error(decision)["reason"]

  def reason_code({:model_error, code}) when is_binary(code), do: code
  def reason_code(other), do: inspect(other)

  @doc false
  def record_provider_cancel_meta(
        job,
        workspace,
        router_choice,
        cancel_reason,
        primary_reason \\ nil,
        failing_choice \\ nil,
        history \\ nil
      ) do
    now = SystemsClock.utc_now()
    prior = history || provider_history(job.args["profile_id"], now)
    # Ordinary retries have no cooldown metadata. Count them only on cancellation.
    retry_start =
      if effective_attempt(job.attempt, lock_snooze_count(job.meta)) > 1 and
           is_nil(job.meta["provider_since_ms"]) and
           not provider_cooldown_snooze_reason?(cancel_reason, primary_reason),
         do: job.inserted_at

    since =
      earliest_since(
        [
          prior.since_at,
          cooldown_time(job.meta["provider_since_ms"], nil),
          cooldown_time(job.meta["provider_cancel_at_ms"], nil),
          retry_start,
          now
        ],
        prior.reset_at
      ) || now

    model_id =
      case model_choice_identifier(router_choice) do
        id when is_binary(id) and id != "" ->
          id

        _ ->
          with agent_id when is_binary(agent_id) and agent_id != "" <-
                 workspace["router_agent_id"],
               {:ok, model} <- RecommendationRuntime.model(agent_id) do
            model_choice_identifier(model)
          else
            _ -> nil
          end
      end

    primary_code =
      case primary_reason do
        nil -> nil
        code when is_binary(code) and code != "" -> code
        other -> reason_code(other)
      end

    failed_fallback_model =
      with failing_id when is_binary(failing_id) and failing_id != "" <-
             model_choice_identifier(failing_choice),
           true <- failing_id != model_id do
        failing_id
      else
        _ -> nil
      end

    attrs =
      %{
        "provider_cancel_reason" => reason_code(cancel_reason),
        "provider_cancel_at_ms" => DateTime.to_unix(now, :millisecond),
        "provider_since_ms" => DateTime.to_unix(since, :millisecond),
        "provider_primary_reason" => primary_code,
        "provider_failed_fallback_model" => failed_fallback_model
      }
      |> then(
        &if(is_binary(model_id), do: Map.put(&1, "provider_cancel_model", model_id), else: &1)
      )

    _ = put_job_meta(job, attrs)
    since
  rescue
    _ -> nil
  end

  @doc false
  def clear_provider_cancel_meta(job) do
    if is_map(job.meta) and
         (not is_nil(job.meta["provider_cancel_reason"]) or
            not is_nil(job.meta["provider_primary_reason"])) do
      _ = put_job_meta(job, @provider_cancel_resume_clear)
    end

    :ok
  end

  @doc false
  def lock_snooze_count(%{"proactive_lock_snoozes" => count})
      when is_integer(count) and count > 0,
      do: count

  def lock_snooze_count(_meta), do: 0

  # Serializes concurrent `ProactiveCheck` runs for the same profile across pods
  # (for example, a regular ingest job and a `wakeup: true` job firing together)
  # without holding a DB connection open across LLM calls.
  @doc false
  def claim_profile_execution(
        %Oban.Job{id: job_id, state: state, attempt: attempt, meta: meta},
        profile_id
      )
      when is_binary(profile_id) do
    persisted_executing? = state == "executing"

    if persisted_executing? and (not is_integer(job_id) or not is_integer(attempt)) do
      :claim_lost
    else
      now_ms = SystemsClock.system_time(:millisecond)
      lock_until_ms = now_ms + @execution_lock_ttl_ms
      legacy_cutoff = DateTime.from_unix!(now_ms - @execution_lock_ttl_ms, :millisecond)

      case Repo.transaction(fn ->
             Ecto.Adapters.SQL.query!(
               Repo,
               "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
               ["proactive_check:" <> profile_id]
             )

             base_query =
               from(j in Oban.Job,
                 where:
                   j.queue == "comma_external" and
                     j.worker == @proactive_check_worker and
                     j.state == "executing" and
                     fragment("?->>'profile_id' = ?", j.args, ^profile_id) and
                     (fragment(
                        "(CASE WHEN (?->>'proactive_lock_until_ms') ~ '^[0-9]+$' THEN (?->>'proactive_lock_until_ms')::bigint ELSE 0 END) > ?",
                        j.meta,
                        j.meta,
                        ^now_ms
                      ) or
                        (fragment("(?->>'proactive_lock_until_ms') IS NULL", j.meta) and
                           not is_nil(j.attempted_at) and
                           j.attempted_at >= ^legacy_cutoff)),
                 limit: 1
               )

             held_query =
               if is_integer(job_id),
                 do: from(j in base_query, where: j.id != ^job_id),
                 else: base_query

             if Repo.exists?(held_query) do
               if persisted_executing? do
                 # Mark this executing row explicitly non-holding (`0`) inside the
                 # advisory-lock transaction before snoozing so a peer fetched in the
                 # same batch does not mistake it for a legacy pod and mutually snooze.
                 {updated, _} =
                   from(j in Oban.Job,
                     where: j.id == ^job_id and j.state == "executing" and j.attempt == ^attempt,
                     update: [
                       set: [
                         meta:
                           fragment(
                             "jsonb_set(coalesce(?, '{}'::jsonb) || ?::jsonb, '{proactive_lock_snoozes}', to_jsonb((CASE WHEN (?->>'proactive_lock_snoozes') ~ '^[0-9]+$' THEN (?->>'proactive_lock_snoozes')::int ELSE 0 END) + 1), true)",
                             j.meta,
                             ^%{"proactive_lock_until_ms" => 0, "proactive_lock_token" => nil},
                             j.meta,
                             j.meta
                           )
                       ]
                     ]
                   )
                   |> Repo.update_all([])

                 if updated == 1, do: :busy, else: :claim_lost
               else
                 :busy
               end
             else
               if persisted_executing? do
                 claim_token = "#{job_id}:#{attempt}:#{now_ms}"

                 case from(j in Oban.Job,
                        where:
                          j.id == ^job_id and j.state == "executing" and j.attempt == ^attempt,
                        select:
                          fragment(
                            "CASE WHEN (?->>'proactive_lock_snoozes') ~ '^[0-9]+$' THEN (?->>'proactive_lock_snoozes')::int ELSE 0 END",
                            j.meta,
                            j.meta
                          ),
                        update: [
                          set: [
                            meta:
                              fragment(
                                "coalesce(?, '{}'::jsonb) || ?::jsonb",
                                j.meta,
                                ^%{
                                  "proactive_lock_until_ms" => lock_until_ms,
                                  "proactive_lock_token" => claim_token,
                                  "billing_denied_at_ms" => nil,
                                  "billing_denied_attempt" => nil
                                }
                              )
                          ]
                        ]
                      )
                      |> Repo.update_all([]) do
                   {1, [lock_snoozes]} -> {:ok, claim_token, lock_snoozes}
                   _ -> :claim_lost
                 end
               else
                 {:ok, nil, lock_snooze_count(meta)}
               end
             end
           end) do
        {:ok, result} -> result
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc false
  def release_profile_execution(job_id, attempt, claim_token)
      when is_integer(job_id) and is_integer(attempt) and is_binary(claim_token) do
    from(j in Oban.Job,
      where:
        j.id == ^job_id and j.attempt == ^attempt and
          fragment("?->>'proactive_lock_token' = ?", j.meta, ^claim_token),
      update: [
        set: [
          meta:
            fragment(
              "coalesce(?, '{}'::jsonb) || ?::jsonb",
              j.meta,
              ^%{"proactive_lock_until_ms" => 0, "proactive_lock_token" => nil}
            )
        ]
      ]
    )
    |> Repo.update_all([])

    :ok
  rescue
    _ -> :ok
  end

  def release_profile_execution(_job_id, _attempt, _claim_token), do: :ok

  @doc false
  def record_billing_cancel_streak(job, profile_id) do
    record_billing_denial(job, profile_id)
    :ok
  end

  @doc false
  def record_billing_denial(job, profile_id) do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    # Carry the start with the streak when Oban prunes the first denial.
    {prev_streak, since} =
      case billing_cooldown_state(profile_id, now) do
        %{streak: streak, since_at: since} -> {streak, Enum.min([since, now], DateTime)}
        :none -> {0, now}
      end

    attrs =
      %{
        "billing_streak" => min(prev_streak + 1, @billing_streak_cap),
        "billing_since_ms" => DateTime.to_unix(since, :millisecond),
        "billing_denied_at_ms" => now_ms
      }
      |> then(fn map ->
        case job do
          %Oban.Job{attempt: attempt} when is_integer(attempt) and attempt > 0 ->
            Map.put(map, "billing_denied_attempt", attempt)

          _ ->
            map
        end
      end)

    case put_job_meta(job, attrs) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("proactive_check billing_streak_meta_failed reason=#{inspect(reason)}")
        :ok
    end

    since
  end

  @doc false
  def put_job_meta(%Oban.Job{id: job_id, state: "executing", attempt: attempt}, attrs)
      when is_integer(job_id) and is_integer(attempt) and is_map(attrs) do
    case from(j in Oban.Job,
           where: j.id == ^job_id and j.state == "executing" and j.attempt == ^attempt,
           update: [set: [meta: fragment("coalesce(?, '{}'::jsonb) || ?::jsonb", j.meta, ^attrs)]]
         )
         |> Repo.update_all([]) do
      {1, _} -> :ok
      _ -> {:error, :meta_update_failed}
    end
  rescue
    _ -> {:error, :meta_update_failed}
  end

  def put_job_meta(_job, _attrs), do: :ok

  @doc false
  def effective_attempt(attempt, lock_snoozes) do
    base = if is_integer(attempt) and attempt > 0, do: attempt, else: 1
    snoozes = if is_integer(lock_snoozes) and lock_snoozes > 0, do: lock_snoozes, else: 0
    max(base - snoozes, 1)
  end

  @doc false
  def failed_judgment?(:model_timed_out), do: true
  def failed_judgment?(:screen_task_crashed), do: true
  def failed_judgment?({:model_error, "permanent_provider_error"}), do: true
  def failed_judgment?(_reason), do: false

  @doc false
  def batch_fatal_error?(reason) do
    not failed_judgment?(reason) and
      reason not in [
        :invalid_attention_decision,
        :invalid_briefing_content,
        :dependency_saturated,
        :batch_aborted
      ]
  end

  @doc false
  def provider_succeeded?({_matter, {:ok, {:handoff, _item, _message}}}), do: true
  def provider_succeeded?({_matter, {:ok, {:settle, _decision, _assessment}}}), do: true
  def provider_succeeded?({_matter, {:ok, :unclear}}), do: true
  def provider_succeeded?(_entry), do: false

  # Order-independent batch fatal selection so concurrent async_stream errors
  # map deterministically to Oban recovery actions:
  #   1. Billing denial (cancel)
  #   2. Account-level provider unavailability (snooze, longest clamped backoff first)
  #   3. Other batch-fatal errors (fast Oban retry)
  @doc false
  def select_batch_fatal(screened, any_provider_succeeded?) do
    screened
    |> Enum.flat_map(fn
      {_matter, {:error, reason} = error} ->
        case batch_fatal_rank(reason, any_provider_succeeded?) do
          nil -> []
          rank -> [{rank, error}]
        end

      _ ->
        []
    end)
    |> Enum.min_by(&elem(&1, 0), fn -> nil end)
    |> case do
      {_rank, error} -> error
      nil -> nil
    end
  end

  defp batch_fatal_rank(reason, any_provider_succeeded?) do
    cond do
      not batch_fatal_error?(reason) ->
        nil

      any_provider_succeeded? and not account_error?(reason) ->
        # The model answered a peer, so this failure belongs to its item.
        nil

      ProactiveSourceError.billing_denied?(reason) ->
        rank = if reason == :insufficient_credits, do: 0, else: 1
        {1, rank, inspect(reason)}

      match?({:billing_unavailable, _}, reason) ->
        {3, 0, inspect(reason)}

      match?({:provider_unavailable, _, _}, reason) ->
        {:provider_unavailable, provider_reason, retry_after_ms} = reason
        {2, -provider_snooze_seconds(retry_after_ms), inspect(provider_reason)}

      true ->
        {3, 1, inspect(reason)}
    end
  end

  @doc false
  # Billing denials and account-level provider outages hold for every matter in
  # the batch, whatever a peer's call returned. A 403/404 may be one item's
  # content.
  def account_error?({:provider_unavailable, reason, _retry_after_ms}),
    do: reason not in ["http_403", "http_404"]

  def account_error?({:billing_unavailable, _}), do: true
  def account_error?(reason), do: ProactiveSourceError.billing_denied?(reason)

  @doc false
  def batch_permanent_provider_outage?(screened) do
    llm_results =
      Enum.reject(screened, fn
        {_m, {:ok, {:settle_local, _, _}}} -> true
        {_m, {:error, :batch_aborted}} -> true
        _ -> false
      end)

    length(llm_results) >= 2 and
      Enum.all?(
        llm_results,
        &match?({_m, {:error, {:model_error, "permanent_provider_error"}}}, &1)
      )
  end

  @doc false
  def pass_batch_fatal([]), do: nil

  def pass_batch_fatal(pairs) do
    any_ok? = Enum.any?(pairs, &provider_succeeded?/1)

    select_batch_fatal(pairs, any_ok?) ||
      if(not any_ok? and batch_permanent_provider_outage?(pairs),
        do: {:error, {:provider_unavailable, "permanent_provider_error", nil}},
        else: nil
      )
  end

  @doc false
  def transient_model_error?({:model_error, reason})
      when reason in ["retryable_provider_error", "transport_error"],
      do: true

  def transient_model_error?(_reason), do: false

  @doc false
  def retryable_with_fallback?({:error, :batch_aborted}), do: true

  def retryable_with_fallback?({:error, reason}),
    do: subscription_fallback_reason?(reason)

  def retryable_with_fallback?(_result), do: false

  @doc false
  # Stops the matters not yet started. A transient model error is one call's
  # failure and leaves its peers running (`select_batch_fatal/2` decides after
  # the batch whether every matter failed).
  def abort_batch_error?({:error, :insufficient_credits}), do: true
  def abort_batch_error?({:error, {:billing_unavailable, _}}), do: true

  def abort_batch_error?({:error, {:provider_unavailable, reason, _}}),
    do: reason not in ["http_403", "http_404"]

  def abort_batch_error?(_result), do: false

  @doc false
  def transient_outage_snooze_seconds(attempt) when is_integer(attempt) and attempt >= 1 do
    step = min(attempt - 1, 6)
    min(@provider_snooze_min_s * Integer.pow(2, step), @provider_snooze_max_s)
  end

  def transient_outage_snooze_seconds(_attempt), do: @provider_snooze_min_s

  @doc false
  def provider_snooze_seconds(retry_after_ms)
      when is_integer(retry_after_ms) and retry_after_ms > 0 do
    retry_after_ms
    |> div(1000)
    |> max(@provider_snooze_min_s)
    |> min(@provider_snooze_max_s)
  end

  def provider_snooze_seconds(_retry_after_ms), do: @provider_snooze_default_s

  @doc false
  def job_error_disposition(reason, attempt, fallback_error \\ nil) do
    attempt = if is_integer(attempt) and attempt > 0, do: attempt, else: 1
    error = fallback_error || {:error, reason}

    cond do
      ProactiveSourceError.billing_denied?(reason) ->
        {:cancel, reason}

      ProactiveSourceError.permanent_provider_error?(reason) ->
        {:cancel, reason}

      match?({:provider_unavailable, _, _}, reason) ->
        {:provider_unavailable, _provider_reason, retry_after_ms} = reason

        if attempt <= @max_provider_snoozes,
          do: {:snooze, provider_snooze_seconds(retry_after_ms)},
          else: {:cancel, reason}

      match?(
        {:model_error, model_reason}
        when model_reason in ["retryable_provider_error", "transport_error"],
        reason
      ) ->
        if attempt <= @max_provider_snoozes,
          do: {:snooze, transient_outage_snooze_seconds(attempt)},
          else: {:cancel, reason}

      true ->
        error
    end
  end

  @doc false
  def next_failure_attention(attention, reason, single_item?, now) do
    attention = attention || %{}
    next_failures = (attention["failures"] || 0) + 1

    isolated? =
      single_item? and
        (next_failures >= 2 or reason == {:model_error, "permanent_provider_error"})

    %{
      "outcome" => "retry",
      "attempts" => attention["attempts"] || 0,
      "failures" => next_failures,
      "isolated" => isolated?,
      "at" => now
    }
    |> preserve_wakeup_state(attention)
  end

  @doc false
  def next_retry_attention(attention, now) do
    prev = attention || %{}
    attempts = (prev["attempts"] || 0) + 1

    base =
      if attempts >= MemberSourceItems.judge_attempts(),
        do: %{"outcome" => "invalid", "at" => now},
        else:
          %{"outcome" => "retry", "attempts" => attempts, "at" => now}
          |> preserve_wakeup_state(prev)

    prev
    |> Map.take(~w(failures isolated))
    |> Map.merge(base)
  end

  defp preserve_wakeup_state(retry_att, prev) when is_map(prev) do
    waiting_anchor =
      cond do
        is_integer(prev["waiting_anchor"]) -> prev["waiting_anchor"]
        prev["outcome"] == "waiting" and is_integer(prev["next_at"]) -> prev["next_at"]
        true -> nil
      end

    waiting_since =
      cond do
        is_integer(prev["waiting_since"]) -> prev["waiting_since"]
        prev["outcome"] == "waiting" and is_integer(prev["at"]) -> prev["at"]
        true -> nil
      end

    retry_att
    |> then(
      &if(is_integer(prev["waiting_checks"]),
        do: Map.put(&1, "waiting_checks", prev["waiting_checks"]),
        else: &1
      )
    )
    |> then(
      &if(is_integer(waiting_since), do: Map.put(&1, "waiting_since", waiting_since), else: &1)
    )
    |> then(
      &if(is_integer(waiting_anchor),
        do: Map.put(&1, "waiting_anchor", waiting_anchor),
        else: &1
      )
    )
  end

  @doc false
  def failures(view), do: get_in(view, ["record", Access.key(:attention), "failures"]) || 0

  # How long items wait after their latest failed judgment: 15 minutes,
  # doubling with each failure, at most 6 hours.
  @doc false
  def failure_backoff(failures),
    do: min(@failure_backoff_ms * Integer.pow(2, max(failures - 1, 0)), @failure_backoff_max_ms)
end
