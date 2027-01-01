defmodule CommaWeb.ProviderAuthWarning do
  @moduledoc """
  Single source of truth for workspace-scoped LLM subscription reauthorization
  warnings (`GET /provider-warning` and `POST /provider-warning/dismiss`).

  Fail-closed to active personal `standard` Workspaces only (never Team, Guest,
  disabled, or `cmft_station`-managed subscriptions). Only surfaces confirmed
  signed-out cloud subscriptions (`status == "login"` and `refresh_deadline == nil`)
  that are actively depended on by the Workspace's default Router, default Worker
  / Task model, active Loops, or online direct runtime subscription bindings
  without a healthy/cooling/refreshing subscription backup.
  """

  alias Comma.Workspaces.Capabilities
  alias CommaWeb.StationPresence

  alias SalixAgent.{
    AccountPool,
    AgentControl,
    AgentModel,
    SubscriptionStore,
    TaskAgent,
    TaskModel
  }

  alias SalixEnv.Registry, as: EnvRegistry
  alias SalixStore.{CasRecord, Ids, Keys, ReadScope}
  alias SalixStore.Stations.Events

  @max_loop_scan 500

  @doc "Returns `{:ok, %{\"warning\" => map() | nil}}` for `workspace`."
  @spec get(map()) :: {:ok, map()} | {:error, term()}
  def get(workspace) when is_map(workspace) do
    with {:ok, tenant_id, group_id} <- eligible_workspace(workspace),
         {:ok, [_ | _] = signed_out} <-
           SubscriptionStore.confirmed_signed_out_subscriptions(tenant_id) do
      warning = select_warning(workspace, tenant_id, group_id, signed_out)
      {:ok, %{"warning" => warning}}
    else
      :ineligible -> {:ok, %{"warning" => nil}}
      {:ok, []} -> {:ok, %{"warning" => nil}}
      {:error, _} = error -> error
    end
  end

  def get(_workspace), do: {:ok, %{"warning" => nil}}

  @doc """
  Persists dismissal of the current outage `epoch` for `profile_id` on the
  account's JSONB value (`outage_dismissed_epoch`) and broadcasts
  `profiles_changed/1` after the DB transaction commits so subscribers
  listening to profile-change events can refresh. Returns the latest
  `{:ok, %{\"warning\" => map() | nil}}`.
  """
  @spec dismiss(map(), map()) :: {:ok, map()} | {:error, term()}
  def dismiss(workspace, params) when is_map(workspace) and is_map(params) do
    with {:ok, profile_id} <- required_string(params["profile_id"]),
         {:ok, target_epoch} <- required_string(params["epoch"]) do
      case eligible_workspace(workspace) do
        {:ok, tenant_id, _group_id} ->
          still? = fn current ->
            confirmed_signed_out?(current) and
              epoch(tenant_id, current) == target_epoch and
              current["outage_dismissed_epoch"] != target_epoch
          end

          case SubscriptionStore.apply_background(
                 tenant_id,
                 profile_id,
                 still?,
                 &Map.put(&1, "outage_dismissed_epoch", target_epoch)
               ) do
            {:ok, _saved} ->
              _ = Events.profiles_changed(tenant_id)
              get(workspace)

            {:error, reason} when reason in [:conflict, :not_found] ->
              get(workspace)

            {:error, _} = error ->
              error
          end

        :ineligible ->
          {:ok, %{"warning" => nil}}
      end
    end
  end

  def dismiss(_workspace, _params), do: {:error, :invalid_input}

  @doc "Deterministic, non-sensitive digest identifying one sign-out cycle of a subscription."
  @spec epoch(String.t(), map()) :: String.t()
  def epoch(tenant_id, %{"id" => account_id} = record)
      when is_binary(tenant_id) and is_binary(account_id) do
    revision = record["credential_revision"] || "legacy"
    :crypto.hash(:sha256, "#{tenant_id}:#{account_id}:#{revision}") |> Base.encode16(case: :lower)
  end

  defp eligible_workspace(workspace) do
    kind = workspace["kind"]
    status = workspace["status"]
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"] || workspace["salix_group_id"]

    if Capabilities.allowed?(kind, :personal_llm_accounts) and
         kind == "standard" and
         status == "active" and
         is_binary(tenant_id) and tenant_id != "" and
         is_binary(group_id) and group_id != "" and
         AccountPool.connection(tenant_id) == :ok do
      {:ok, tenant_id, group_id}
    else
      :ineligible
    end
  end

  defp select_warning(workspace, tenant_id, group_id, signed_out) do
    ReadScope.run(fn ->
      router_agent_id = workspace["router_agent_id"] || workspace["salix_router_agent_id"]
      worker_agent_id = workspace["default_worker_agent_id"] || workspace["salix_worker_agent_id"]
      group_state = read_group(tenant_id, group_id)

      with nil <- match_priority_1_router(tenant_id, group_id, router_agent_id, signed_out),
           {nil, seen_worker_ids} <-
             match_priority_2_worker(
               tenant_id,
               group_id,
               group_state,
               worker_agent_id,
               signed_out
             ),
           nil <-
             match_priority_3_active_loops(
               tenant_id,
               group_id,
               group_state,
               MapSet.new(Enum.filter([router_agent_id | seen_worker_ids], &is_binary/1)),
               signed_out
             ),
           nil <- match_priority_4_stations(tenant_id, group_id, signed_out) do
        nil
      else
        %{} = matched -> format_warning(tenant_id, matched)
        {%{} = matched, _seen_worker_ids} -> format_warning(tenant_id, matched)
      end
    end)
  end

  defp match_priority_1_router(tenant_id, group_id, router_agent_id, signed_out) do
    choices = agent_catalog_choices(tenant_id, group_id, List.wrap(router_agent_id), :router)
    pick_matching_account(tenant_id, choices, signed_out)
  end

  defp match_priority_2_worker(_tenant_id, _group_id, :unavailable, _worker_agent_id, _signed_out) do
    {nil, []}
  end

  defp match_priority_2_worker(tenant_id, group_id, {:ok, group}, worker_agent_id, signed_out) do
    task_agent_id = TaskAgent.of_group(group)

    worker_ids =
      [worker_agent_id, task_agent_id]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    task_model = TaskModel.of_group(group)
    task_model_choice = if(catalog_choice?(task_model), do: [task_model], else: [])

    choices =
      (agent_catalog_choices(tenant_id, group_id, worker_ids, {:ok, group}) ++ task_model_choice)
      |> dedup_choices()

    {pick_matching_account(tenant_id, choices, signed_out), worker_ids}
  end

  defp match_priority_3_active_loops(
         tenant_id,
         group_id,
         group_state,
         already_checked_ids,
         signed_out
       ) do
    loop_limit =
      SalixAgent.Loops.max_active_per_group()
      |> max(100)
      |> min(@max_loop_scan)

    case SalixStore.Loops.list_active_agent_ids_by_group(group_id, loop_limit) do
      {:ok, agent_ids} ->
        remaining_ids = Enum.reject(agent_ids, &MapSet.member?(already_checked_ids, &1))
        choices = agent_catalog_choices(tenant_id, group_id, remaining_ids, group_state)
        pick_matching_account(tenant_id, choices, signed_out)

      _ ->
        nil
    end
  end

  defp match_priority_4_stations(tenant_id, group_id, signed_out) do
    match_direct_online_bindings(tenant_id, group_id, signed_out, online_presence_ids(group_id))
  end

  defp match_direct_online_bindings(tenant_id, group_id, signed_out, presence_ids) do
    signed_out_ids = Enum.map(signed_out, & &1["id"])
    signed_out_by_id = Map.new(signed_out, &{&1["id"], &1})

    case SubscriptionStore.bound_device_accounts(tenant_id, group_id, signed_out_ids) do
      {:ok, [_ | _] = pairs} ->
        online_bound_ids =
          pairs
          |> Enum.map(fn {_account_id, device_id} -> device_id end)
          |> Enum.uniq()
          |> Enum.filter(fn device_id ->
            MapSet.member?(presence_ids, device_id) or
              connected_device?(tenant_id, group_id, device_id)
          end)
          |> MapSet.new()

        pairs
        |> Enum.filter(fn {_account_id, device_id} ->
          MapSet.member?(online_bound_ids, device_id)
        end)
        |> Enum.map(fn {account_id, _device_id} -> Map.get(signed_out_by_id, account_id) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq_by(& &1["id"])
        |> case do
          [] -> nil
          hits -> Enum.min_by(hits, & &1["id"])
        end

      _ ->
        nil
    end
  end

  defp online_presence_ids(group_id) do
    StationPresence.online(group_id)
  rescue
    _ -> MapSet.new()
  end

  defp connected_device?(tenant_id, group_id, device_id) do
    match?({:ok, %{"status" => "connected"}}, safe_get_device(tenant_id, group_id, device_id))
  end

  defp safe_get_device(tenant_id, group_id, device_id) do
    EnvRegistry.get_device(tenant_id, group_id, device_id)
  rescue
    _ -> {:error, :unavailable}
  end

  defp read_group(tenant_id, group_id)
       when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    if Ids.valid_group_id_for_tenant?(group_id, tenant_id) do
      key = Keys.ctl_group(group_id)

      case ReadScope.fetch({:record, key}, fn -> CasRecord.get(key) end) do
        {:ok, %{"tenant_id" => ^tenant_id} = group} -> {:ok, group}
        {:error, :not_found} -> {:ok, %{}}
        _ -> :unavailable
      end
    else
      :unavailable
    end
  end

  defp read_group(_tenant_id, _group_id), do: :unavailable

  defp agent_catalog_choices(tenant_id, group_id, agent_ids, group_state) do
    valid_ids =
      agent_ids
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    if valid_ids == [] do
      []
    else
      records_by_id =
        case AgentControl.get_records(tenant_id, group_id, valid_ids) do
          {:ok, map} when is_map(map) -> map
          _ -> %{}
        end

      task_agent_id =
        case group_state do
          {:ok, %{} = group} -> group["task_agent_id"]
          _ -> nil
        end

      valid_ids
      |> Enum.flat_map(fn agent_id ->
        case Map.fetch(records_by_id, agent_id) do
          {:ok, record} -> [record]
          :error -> []
        end
      end)
      |> Enum.uniq_by(fn record ->
        {
          record["role"],
          is_binary(task_agent_id) and record["agent_id"] == task_agent_id,
          record["model"]
        }
      end)
      |> Enum.flat_map(fn record ->
        with {:ok, choice, _source} <- agent_effective_choice(record, group_state),
             true <- catalog_choice?(choice) do
          [choice]
        else
          _ -> []
        end
      end)
      |> dedup_choices()
    end
  end

  defp agent_effective_choice(%{"role" => "worker"}, :unavailable) do
    {:error, :unavailable}
  end

  defp agent_effective_choice(%{"role" => "worker"} = record, {:ok, group}) when is_map(group) do
    AgentModel.worker_session_choice_for_group(record, group, :selection)
  end

  defp agent_effective_choice(record, _group_state) do
    AgentModel.execution_choice(record)
  end

  defp dedup_choices(choices) do
    Enum.uniq_by(choices, fn choice -> {choice["model"], choice["profile_id"]} end)
  end

  defp catalog_choice?(%{"kind" => "catalog", "model" => model} = choice)
       when is_binary(model) and model != "" do
    choice["platform"] != true
  end

  defp catalog_choice?(_choice), do: false

  defp pick_matching_account(_tenant_id, [], _signed_out), do: nil

  defp pick_matching_account(tenant_id, choices, signed_out) do
    {hits, _cache} =
      Enum.reduce(choices, {[], %{}}, fn choice, {acc, cache} ->
        case choice["profile_id"] do
          pin when is_binary(pin) and pin != "" ->
            matched = Enum.filter(signed_out, &(&1["id"] == pin))
            {matched ++ acc, cache}

          _unpinned ->
            model = choice["model"]

            {has_backup?, cache} =
              case Map.fetch(cache, model) do
                {:ok, cached} ->
                  {cached, cache}

                :error ->
                  value = AccountPool.effective_subscription_for_model?(tenant_id, model)
                  {value, Map.put(cache, model, value)}
              end

            if has_backup? do
              {acc, cache}
            else
              matched =
                Enum.filter(signed_out, &AccountPool.subscription_record_serves?(&1, model))

              {matched ++ acc, cache}
            end
        end
      end)

    case hits do
      [] -> nil
      list -> Enum.min_by(list, & &1["id"])
    end
  end

  defp format_warning(tenant_id, account) do
    current_epoch = epoch(tenant_id, account)

    %{
      "profile_id" => account["id"],
      "provider" => account["source"],
      "account_label" => account_label(account),
      "epoch" => current_epoch,
      "dismissed" => account["outage_dismissed_epoch"] == current_epoch
    }
  end

  defp account_label(record) do
    [record["name"], record["email"]]
    |> Enum.find(fn value -> is_binary(value) and String.trim(value) != "" end)
    |> case do
      nil -> nil
      value -> String.trim(value)
    end
  end

  defp confirmed_signed_out?(
         %{
           "credential" => "subscription",
           "disabled" => false,
           "status" => "login"
         } = record
       ) do
    record["managed_by"] != "cmft_station" and is_nil(record["refresh_deadline"])
  end

  defp confirmed_signed_out?(_record), do: false

  defp required_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed != "", do: {:ok, trimmed}, else: {:error, :invalid_input}
  end

  defp required_string(_value), do: {:error, :invalid_input}
end
