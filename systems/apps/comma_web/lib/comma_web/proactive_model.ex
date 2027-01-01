defmodule CommaWeb.ProactiveModel do
  @moduledoc """
  Unified transient model resolution and reactive fallback for personal
  background proactive judgments.

  For an unpinned, non-`PlatformRouter` `catalog` choice on an active
  single-owner personal `standard` Workspace (non-privacy, non-guest,
  non-Team, non-CFT), resolves at most three ephemeral candidates without
  ever mutating persisted `Agent.model`:

    1. `C1` — primary `catalog` choice (skipped at preflight when known
       un-dispatchable, e.g. signed-out or cooling)
    2. `C2` — at most one alternative healthy tenant subscription
       (`allow_paid: false`)
    3. `C3` — governed platform `router` tier marked with
       `require_free_router_exemption: true` (hard-locked to zero-credit
       `free_router_model` admission in `SalixAgent.LLM`)
  """

  require Logger

  alias Comma.Billing.RouterModels
  alias Comma.Workspaces
  alias CommaWeb.ProactiveCheck.Cooldowns
  alias CommaWeb.RecommendationRuntime
  alias SalixAgent.{AccountPool, AgentControl, AgentModel, GroupContext, ModelChoice}

  @free_router_flag :require_free_router_exemption

  @free_router_refusal_codes ~w(
    free_router_exemption_required
    insufficient_credits
    model_not_in_plan
    hosted_model_policy_conflict
    pricing_unavailable
    account_inactive
    missing_account
    sandbox_restricted
    fee_control_error
  )

  @doc false
  def mark_free_router_fallback(%{} = choice), do: Map.put(choice, @free_router_flag, true)

  @doc false
  def free_router_fallback?(%{@free_router_flag => true}), do: true
  def free_router_fallback?(_choice), do: false

  @doc false
  def unwrap_free_router_fallback(%{@free_router_flag => true} = choice),
    do: {true, Map.delete(choice, @free_router_flag)}

  def unwrap_free_router_fallback(choice), do: {false, choice}

  @doc false
  def put_free_router_requirement(llm_opts, true) when is_map(llm_opts),
    do: Map.put(llm_opts, "require_free_router_exemption", true)

  def put_free_router_requirement(llm_opts, true) when is_list(llm_opts),
    do: Keyword.put(llm_opts, :require_free_router_exemption, true)

  def put_free_router_requirement(llm_opts, _require?), do: llm_opts

  @doc false
  def free_router_refusal?({:error, reason}), do: free_router_refusal?(reason)
  def free_router_refusal?(:insufficient_credits), do: true
  def free_router_refusal?({:billing_unavailable, _reason}), do: true

  def free_router_refusal?({:provider_unavailable, code, _retry_after_ms})
      when code in @free_router_refusal_codes,
      do: true

  def free_router_refusal?(_reason), do: false

  @doc false
  def fallback_eligible?(workspace, choice) do
    Cooldowns.fallback_eligible_choice?(choice) and personal_workspace?(workspace)
  end

  @doc false
  def personal_workspace?(workspace) when is_map(workspace) do
    group_id = workspace["default_group_id"] || workspace["salix_group_id"]
    tenant_id = workspace["salix_tenant_id"]
    router_agent_id = workspace["router_agent_id"]

    with true <- workspace["kind"] in [nil, "standard"],
         true <- is_nil(workspace["home_group_id"]),
         false <- match?([_, _ | _], workspace["members"]),
         true <- workspace["status"] in [nil, "active", "ready"],
         true <- is_binary(group_id) and group_id != "",
         true <- is_binary(tenant_id) and tenant_id != "",
         true <- is_binary(router_agent_id) and router_agent_id != "",
         {:ok, record} <- Workspaces.get_by_group(group_id),
         true <- record["kind"] == "standard" and record["status"] == "active",
         true <- record["salix_tenant_id"] == tenant_id,
         true <- record["router_agent_id"] == router_agent_id,
         true <- Workspaces.personal_owner?(record, record["owner_user_id"]),
         true <-
           not is_binary(workspace["owner_user_id"]) or
             workspace["owner_user_id"] == record["owner_user_id"],
         true <- not is_binary(workspace["id"]) or workspace["id"] == record["id"],
         {:ok, %{} = group} <- GroupContext.get(group_id, tenant_id),
         true <- group["project_kind"] != "privacy" do
      true
    else
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def personal_workspace?(_workspace), do: false

  @doc false
  def free_router_candidate(workspace) when is_map(workspace) do
    with true <- personal_workspace?(workspace),
         agent_id when is_binary(agent_id) and agent_id != "" <- workspace["router_agent_id"],
         tenant_id when is_binary(tenant_id) and tenant_id != "" <- workspace["salix_tenant_id"],
         {:ok, record} <- AgentControl.get_record(agent_id),
         true <- record["role"] == "router",
         {:ok, platform_default, :platform_default} <- AgentModel.platform_default("router"),
         {:ok, governed} <- AgentModel.session_choice(platform_default, record),
         clean = sanitize_platform_choice(governed),
         true <- platform_router_choice?(clean),
         {:ok, llm_opts} <- ModelChoice.resolve_llm(clean, tenant_id),
         {:ok, true} <- RouterModels.free_model_config?(workspace, llm_opts) do
      {:ok, mark_free_router_fallback(clean)}
    else
      _ -> :none
    end
  rescue
    _ -> :none
  catch
    :exit, _ -> :none
  end

  def free_router_candidate(_workspace), do: :none

  @doc false
  def exclude_catalog_models(exclude_ids) when is_list(exclude_ids) do
    exclude_ids
    |> Enum.flat_map(fn
      "catalog:" <> rest -> [rest |> String.split(":", parts: 2) |> hd()]
      "platform:" <> _ -> []
      "runtime:" <> _ -> []
      id when is_binary(id) and id != "" -> [id]
      _ -> []
    end)
    |> Enum.uniq()
  end

  @doc false
  def free_router_excluded?(free_choice, exclude_ids)
      when is_map(free_choice) and is_list(exclude_ids) do
    id = Cooldowns.model_choice_identifier(free_choice)

    is_binary(id) and
      Enum.any?(exclude_ids, fn
        ^id -> true
        "platform:router" -> String.starts_with?(id, "platform:router")
        _ -> false
      end)
  end

  @doc false
  def resolve_preflight(workspace, primary_choice, opts \\ [])
      when is_map(workspace) and is_map(primary_choice) and is_list(opts) do
    exclude_models = Keyword.get(opts, :exclude_models, [])
    allow_platform? = Keyword.get(opts, :allow_platform_fallback, true) == true
    tenant_id = workspace["salix_tenant_id"]

    if fallback_eligible?(workspace, primary_choice) and is_binary(tenant_id) do
      primary_id = primary_choice["model"]
      pool_connected? = AccountPool.connection(tenant_id) == :ok

      if pool_connected? and AccountPool.choice_dispatchable?(tenant_id, primary_choice) do
        {:primary, primary_choice}
      else
        case next_fallback(
               workspace,
               primary_choice,
               [primary_choice],
               {:provider_unavailable, "subscription_accounts_unavailable", nil},
               exclude_models: exclude_models,
               allow_platform_fallback: allow_platform?
             ) do
          {:ok, fallback_choice} -> {:fallback, fallback_choice, primary_id}
          :none -> {:primary, primary_choice}
        end
      end
    else
      {:primary, primary_choice}
    end
  end

  @doc false
  def next_fallback(workspace, primary_choice, attempted_choices, failure_reason, opts \\ [])
      when is_map(workspace) and is_map(primary_choice) and is_list(attempted_choices) and
             is_list(opts) do
    exclude_models = Keyword.get(opts, :exclude_models, [])
    allow_platform? = Keyword.get(opts, :allow_platform_fallback, true) == true
    tenant_id = workspace["salix_tenant_id"]

    if fallback_eligible?(workspace, primary_choice) and
         Cooldowns.subscription_fallback_reason?(failure_reason) and
         is_binary(tenant_id) do
      primary_id = primary_choice["model"]
      c2_used? = Enum.any?(attempted_choices, &alternative_subscription_choice?(&1, primary_id))
      c3_used? = Enum.any?(attempted_choices, &platform_candidate?/1)

      attempted_catalog_ids =
        attempted_choices
        |> Enum.flat_map(fn
          %{"kind" => "catalog", "model" => m} when is_binary(m) and m != "" -> [m]
          _ -> []
        end)

      exclude_catalog =
        [primary_id | attempted_catalog_ids ++ exclude_catalog_models(exclude_models)]
        |> Enum.uniq()

      attempted_identifiers =
        attempted_choices
        |> Enum.map(&Cooldowns.model_choice_identifier/1)
        |> Enum.filter(&is_binary/1)

      exclude_all = Enum.uniq(attempted_identifiers ++ exclude_models)

      cond do
        c3_used? ->
          :none

        not c2_used? and AccountPool.connection(tenant_id) == :ok ->
          case AccountPool.fallback_subscription_model(tenant_id, exclude_catalog) do
            {:ok, fallback_id} ->
              {:ok, %{"kind" => "catalog", "model" => fallback_id, "allow_paid" => false}}

            :none ->
              maybe_free_router(workspace, allow_platform?, exclude_all)
          end

        true ->
          maybe_free_router(workspace, allow_platform?, exclude_all)
      end
    else
      :none
    end
  end

  @doc """
  Runs a single toolless background judgment with preflight resolution and
  bounded reactive fallback (`C1 -> C2 -> C3`) sharing `timeout_ms`.
  """
  def run_with_fallback(workspace, timeout_ms, fun, opts \\ [])
      when is_map(workspace) and is_integer(timeout_ms) and timeout_ms > 0 and
             is_function(fun, 2) and is_list(opts) do
    agent_id = Keyword.get(opts, :agent_id) || workspace["router_agent_id"]
    caller = Keyword.get(opts, :caller, "proactive")
    deadline_ms = SystemsClock.monotonic_time(:millisecond) + timeout_ms

    primary_result =
      case Keyword.get(opts, :primary_model) do
        %{} = explicit -> {:ok, explicit}
        _ -> RecommendationRuntime.model(agent_id)
      end

    with {:ok, primary_choice} <- primary_result do
      case resolve_preflight(workspace, primary_choice, opts) do
        {:fallback, fallback_choice, from_id} ->
          log_fallback(
            caller,
            "preflight",
            from_id,
            fallback_choice,
            "subscription_accounts_unavailable"
          )

          preflight_error =
            {:error, {:provider_unavailable, "subscription_accounts_unavailable", nil}}

          run_loop(
            workspace,
            primary_choice,
            fallback_choice,
            [primary_choice, fallback_choice],
            preflight_error,
            deadline_ms,
            caller,
            opts,
            fun
          )

        {:primary, choice} ->
          run_loop(
            workspace,
            primary_choice,
            choice,
            [choice],
            nil,
            deadline_ms,
            caller,
            opts,
            fun
          )
      end
    end
  end

  defp run_loop(
         workspace,
         primary_choice,
         active_choice,
         attempted_choices,
         last_subscription_error,
         deadline_ms,
         caller,
         opts,
         fun
       ) do
    remaining_ms = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining_ms <= 0 do
      last_subscription_error || {:error, :model_timed_out}
    else
      case fun.(active_choice, remaining_ms) do
        {:error, reason} = error ->
          cond do
            free_router_fallback?(active_choice) and free_router_refusal?(reason) ->
              last_subscription_error || error

            Cooldowns.subscription_fallback_reason?(reason) ->
              case next_fallback(workspace, primary_choice, attempted_choices, reason, opts) do
                {:ok, next_choice} ->
                  log_fallback(
                    caller,
                    "reactive",
                    Cooldowns.model_choice_identifier(active_choice) || primary_choice["model"],
                    next_choice,
                    Cooldowns.reason_code(reason)
                  )

                  run_loop(
                    workspace,
                    primary_choice,
                    next_choice,
                    attempted_choices ++ [next_choice],
                    error,
                    deadline_ms,
                    caller,
                    opts,
                    fun
                  )

                :none ->
                  error
              end

            true ->
              error
          end

        other ->
          other
      end
    end
  end

  defp maybe_free_router(_workspace, false, _exclude_all), do: :none

  defp maybe_free_router(workspace, true, exclude_all) do
    case free_router_candidate(workspace) do
      {:ok, free_choice} ->
        if free_router_excluded?(free_choice, exclude_all), do: :none, else: {:ok, free_choice}

      :none ->
        :none
    end
  end

  defp alternative_subscription_choice?(%{"kind" => "catalog", "model" => model}, primary_id)
       when is_binary(model) and model != primary_id,
       do: true

  defp alternative_subscription_choice?(_choice, _primary_id), do: false

  defp platform_candidate?(%{"kind" => "platform"}), do: true
  defp platform_candidate?(choice), do: free_router_fallback?(choice)

  defp sanitize_platform_choice(%{} = choice), do: Map.take(choice, ~w(kind tier model))
  defp sanitize_platform_choice(_choice), do: %{}

  defp platform_router_choice?(%{"kind" => "platform", "tier" => "router"}), do: true
  defp platform_router_choice?(_choice), do: false

  defp log_fallback(caller, phase, from, to_choice, reason) do
    to_id = Cooldowns.model_choice_identifier(to_choice) || "unknown"

    Logger.info(
      "proactive_model_fallback caller=#{caller} phase=#{phase} from=#{from} to=#{to_id} reason=#{reason}"
    )
  end
end
