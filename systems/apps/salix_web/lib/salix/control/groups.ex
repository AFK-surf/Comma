defmodule Salix.Control.Groups do
  @moduledoc """
  Group control-plane API.
  """

  alias Salix.Control.{PluginCatalogCache, Store, Tenants}
  alias SalixStore.{Ids, Keys}

  @generated_id_retries 5
  @writable_fields ~w(
    name
    description
    operator
    purpose
    hidden
    router_agent_id
    billing_owner
    memory_ask_worker_enabled
    control_command_vfs_enabled
    condensed_workspace_enabled
    task_model_selection
    memory_writers
    search_group_ids
    ifc
    inbound_whitelist
    lead_principals
    department_principals
    inbound_sync
    strict_governance
    lead_user_ids
  )

  # Set once when the Group is created and never changed: the CFT Project's
  # immutable `kind` (`BridgeForTeams.Schema.Project`), which decides what
  # Feishu and Lark events the Group's connects admit
  # (`SalixIM.LarkSuiteInboundGate`). A Group without it is `"standard"`.
  @create_only_fields ~w(project_kind)

  @search_group_ids_max 64
  @description_max 500

  # Who may reach the Group's Router through its Feishu and Lark connects
  # (`SalixIM.LarkSuiteInboundGate`): anyone until `restricted` is true, then
  # the provider users in `members` (and, outside a `"cxo"` Group, those in
  # `lead_principals`). A `"cxo"` Group is always restricted, and only the
  # CFT owner sync writes its `members` (`BridgeForTeams.InboundPrincipals`).
  # A Department whitelist is larger than a memory writer list, so the bound is
  # its own.
  @inbound_whitelist_max 500
  @inbound_whitelist_departments_max 50

  # The provider users who stand for the Swarm's explicit leads
  # (`BridgeForTeams.Memberships.explicit_project_admin_ids/1`) on each of the
  # Group's Feishu and Lark connects. Only the CFT sync writes it.
  @lead_principals_max 500

  # The provider users expanded from the Swarm's selected Feishu/Lark
  # departments (`inbound_whitelist.departments`). Written only by the CFT
  # inbound principal sync, kept separate from manual `inbound_whitelist.members`
  # so periodic syncs never overwrite manual or card-approved entries.
  @department_principals_max 2_000

  # The last outcome of the CFT inbound principal sync, for the Data policy
  # page: when it ran, each department rule's expanded count and whether its
  # directory read failed or was cut at `@department_principals_max`, and how
  # many leads or owners no directory could name. Only the CFT sync writes it.
  @inbound_sync_statuses ~w(ok failed truncated)

  # The CFT organization's strict Swarm governance switch
  # (`BridgeForTeams.SwarmGovernance`), written only by the CFT sync. While it
  # is `true`, only a lead in `lead_principals` gets a welcome for adding the
  # bot to a chat (`SalixIM.LarkChatJoin`), has a personal Feishu or Lark
  # sign-in used or started (`Salix.Bindings.IMUserAccounts`,
  # `SalixAgent.Tools.OAuth`), or renames a Worker (`SalixAgent.AgentManagement`).
  # `lead_user_ids` are the same leads' CFT user ids, for an account a lead
  # connected on the CFT dashboard (`SalixAgent.SwarmGovernance`).

  # Who may make the Router change /memory (`SalixAgent.Tools.Memory`):
  # anyone until `restricted` is true, then only the provider users named in
  # `writers`. The list is kept while the switch is off.
  @memory_writers_max 50

  # Who may have the Group's agents search other Groups
  # (`SalixAgent.Tools.GroupSearch`): the provider users in
  # `ifc.supervisors`. The record keeps the key's historical name; nothing
  # else under `ifc` is read or kept.
  @supervisors_max 50

  def list(tenant_id) do
    if Ids.valid_tenant_id?(tenant_id) do
      tenant_id
      |> Keys.ctl_groups_prefix_for_tenant()
      |> Store.list_keyed_records()
      |> Enum.flat_map(fn
        {key, %{"group_id" => group_id} = group} ->
          if key == Keys.ctl_group(group_id) and valid_record?(group_id, group) and
               group["tenant_id"] == tenant_id,
             do: [without_legacy_fields(group)],
             else: []

        _ ->
          []
      end)
      |> Enum.filter(&visible_group?/1)
    else
      []
    end
  end

  def get(id) do
    if Ids.valid_group_id?(id) do
      case Store.get_record(Keys.ctl_group(id)) do
        {:ok, group} ->
          if valid_record?(id, group),
            do: {:ok, without_legacy_fields(group)},
            else: {:error, :not_found}

        {:error, _} = error ->
          error
      end
    else
      {:error, :not_found}
    end
  end

  def get(id, tenant_id) do
    with true <- Ids.valid_group_id_for_tenant?(id, tenant_id),
         {:ok, group} <- get(id),
         true <- group["tenant_id"] == tenant_id and visible_group?(group) do
      {:ok, group}
    else
      false -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  @doc """
  Loads a group for runtime billing and metering inside `tenant_id`.

  Hidden Collaborative Task Groups (`purpose: "collaboration"`, `hidden: true`)
  stay absent from public tenant catalogs (`get/2`) while still resolving their
  host `billing_owner` for LLM proxy and station metering.
  """
  def get_for_runtime(id, tenant_id) do
    with true <- Ids.valid_group_id_for_tenant?(id, tenant_id),
         {:ok, group} <- get(id),
         true <-
           group["tenant_id"] == tenant_id and
             (visible_group?(group) or group["purpose"] == "collaboration") do
      {:ok, group}
    else
      false -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  def create(attrs, tenant_id) when is_map(attrs) do
    attrs = stringify_keys(attrs)

    cond do
      Store.present?(attrs["group_id"]) or Store.present?(attrs["tenant_id"]) ->
        {:error, {:bad_request, "group identity is generated by the group owner"}}

      # Only the CFT Project that owns a preallocated Group sets its kind.
      Map.has_key?(attrs, "project_kind") ->
        {:error, {:bad_request, "project_kind is set by the group's project"}}

      true ->
        create_generated(
          Map.drop(attrs, ["group_id", "tenant_id"]),
          tenant_id,
          @generated_id_retries
        )
    end
  end

  def create_preallocated(attrs, tenant_id, group_id)
      when is_map(attrs) and is_binary(tenant_id) and is_binary(group_id) do
    attrs = attrs |> stringify_keys() |> Map.drop(["group_id", "tenant_id"])

    if Ids.valid_group_id_for_tenant?(group_id, tenant_id) do
      ensure_preallocated(attrs, tenant_id, group_id)
    else
      {:error, {:bad_request, "invalid group_id for tenant"}}
    end
  end

  def create_preallocated(_attrs, _tenant_id, _group_id),
    do: {:error, {:bad_request, "invalid preallocated group"}}

  def update(id, attrs) when is_map(attrs) do
    with {:ok, group} <- get(id),
         {:ok, attrs} <- normalize_update_attrs(attrs),
         :ok <- validate_memory_ask_worker_enabled(attrs),
         :ok <- validate_control_command_vfs_enabled(attrs),
         :ok <- validate_boolean(attrs, "condensed_workspace_enabled"),
         :ok <- SalixIM.TaskModelSelection.validate(attrs["task_model_selection"]),
         :ok <- validate_memory_writers(attrs),
         :ok <- validate_supervisors(attrs),
         :ok <- validate_inbound_whitelist(attrs, group["project_kind"]),
         :ok <- validate_lead_principals(attrs),
         :ok <- validate_department_principals(attrs),
         :ok <- validate_inbound_sync(attrs),
         :ok <- validate_boolean(attrs, "strict_governance"),
         :ok <- validate_lead_user_ids(attrs),
         :ok <- validate_description(attrs),
         :ok <- validate_boolean(attrs, "operator"),
         :ok <- validate_group_agent_refs(attrs, group["tenant_id"], group["group_id"]),
         {:ok, attrs} <-
           normalize_search_group_ids(attrs, group["tenant_id"], group["group_id"]) do
      update_group_record(id, attrs)
    end
  end

  def update(_id, _attrs), do: {:error, {:bad_request, "invalid request body"}}

  def update(id, attrs, tenant_id) when is_map(attrs) do
    with {:ok, _group} <- get(id, tenant_id) do
      update(id, attrs)
    end
  end

  def update(_id, _attrs, _tenant_id), do: {:error, {:bad_request, "invalid request body"}}

  @doc """
  Retire the Group's Cloud VM for good (`SalixAgent.Sandboxes.cloud_vm_retired?/1`):
  no Agent of it starts one or places a Task there again. A Group already
  retired is left as it is; one that is gone is `{:error, :not_found}`.
  """
  def retire_cloud_vm(id, tenant_id) when is_binary(id) and is_binary(tenant_id) do
    field = SalixAgent.Sandboxes.field()

    with {:ok, group} <- get(id, tenant_id) do
      if group[field] == true do
        :ok
      else
        case Store.update_record(Keys.ctl_group(id), &Map.put(&1, field, true)) do
          {:ok, _group} -> :ok
          {:error, _} = error -> error
        end
      end
    end
  end

  def retire_cloud_vm(_id, _tenant_id), do: {:error, :not_found}

  @doc """
  Turns the CXO global read of a `"cxo"` Group on or off (`cxo_global_read`).
  Only the CFT sync (`Salix.Control.CxoGlobalRead`) calls it: the field is not
  in `@writable_fields`, so no Group create or update can set it. Turning it on
  for any other Group is `{:error, {:bad_request, _}}`.
  """
  def set_cxo_global_read(id, tenant_id, enabled) when is_boolean(enabled) do
    with {:ok, group} <- get(id, tenant_id) do
      current = group["cxo_global_read"] == true

      cond do
        enabled and group["project_kind"] != "cxo" ->
          {:error, {:bad_request, "cxo_global_read is only for a cxo group"}}

        current == enabled ->
          {:ok, group}

        true ->
          Store.update_record(Keys.ctl_group(id), &Map.put(&1, "cxo_global_read", enabled))
      end
    end
  end

  def set_cxo_global_read(_id, _tenant_id, _enabled),
    do: {:error, {:bad_request, "cxo_global_read must be a boolean"}}

  @doc """
  Adds one provider user key to a `"standard"` Group's inbound whitelist
  `members`, for an approved join request
  (`SalixIM.LarkSuiteWhitelistRequests`). The write is a conditional one on
  the Group record, so a concurrent edit is never lost. A key already listed
  is `:ok` with no write. A `"cxo"` or `"privacy"` Group is
  `{:error, :inbound_whitelist_locked}`; a full list (#{@inbound_whitelist_max}
  keys) is `{:error, :inbound_whitelist_full}`, with nobody removed.
  """
  @spec add_inbound_whitelist_member(String.t(), String.t()) :: :ok | {:error, term()}
  def add_inbound_whitelist_member(id, key) when is_binary(id) and is_binary(key) do
    with {:ok, group} <- get(id),
         :ok <- whitelist_member_kind(group),
         true <- provider_user_key?(key) || {:error, :invalid_principal} do
      result =
        Store.update_record_checked(Keys.ctl_group(id), fn group ->
          whitelist = group["inbound_whitelist"]
          members = if is_map(whitelist), do: List.wrap(whitelist["members"]), else: []

          cond do
            whitelist_member_kind(group) != :ok -> {:error, :inbound_whitelist_locked}
            key in members -> {:error, :already_listed}
            length(members) >= @inbound_whitelist_max -> {:error, :inbound_whitelist_full}
            true -> {:ok, put_whitelist_member(group, whitelist, members, key)}
          end
        end)

      case result do
        {:ok, _group} -> :ok
        {:error, :already_listed} -> :ok
        {:error, _reason} = error -> error
      end
    end
  end

  def add_inbound_whitelist_member(_id, _key), do: {:error, :invalid_principal}

  @doc """
  Atomically patches `inbound_whitelist` on a `"standard"` Group using CAS
  (`Store.update_record_checked/2`), preserving fields not named in `patch` so
  concurrent edits and whitelist-card approvals never overwrite one another.

  Supported keys in `patch`:
    * `"restricted"` (`boolean`)
    * `"deny_external"` (`boolean`)
    * `"members"` (`[provider_user_key]`, full replacement)
    * `"add_member"` (`provider_user_key`)
    * `"remove_member"` (`provider_user_key`)
    * `"departments"` (`[rule]`, full replacement)
    * `"add_department"` (`rule`)
    * `"remove_department"` (`%{"connect_id" => _, "department_id" => _}`)

  When a department rule is removed or narrowed (`include_children: true -> false`),
  existing `department_principals` entries for the affected connect(s) are pruned
  atomically in the same write so revocation takes effect immediately.
  """
  @spec patch_inbound_whitelist(String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def patch_inbound_whitelist(id, tenant_id, patch)
      when is_binary(id) and is_binary(tenant_id) and is_map(patch) do
    with {:ok, group} <- get(id, tenant_id),
         :ok <- whitelist_member_kind(group),
         :ok <- validate_inbound_whitelist_patch(patch) do
      Store.update_record_checked(Keys.ctl_group(id), fn current ->
        cond do
          current["tenant_id"] != tenant_id ->
            {:error, :not_found}

          whitelist_member_kind(current) != :ok ->
            {:error, :inbound_whitelist_locked}

          true ->
            apply_inbound_whitelist_patch(current, patch)
        end
      end)
    end
  end

  def patch_inbound_whitelist(_id, _tenant_id, _patch),
    do: {:error, {:bad_request, "invalid inbound_whitelist patch"}}

  defp validate_inbound_whitelist_patch(patch) do
    allowed =
      ~w(restricted deny_external members add_member remove_member departments add_department remove_department)

    extra = Map.keys(patch) -- allowed

    cond do
      extra != [] ->
        {:error, {:bad_request, "unknown inbound_whitelist patch keys"}}

      Map.has_key?(patch, "restricted") and not is_boolean(patch["restricted"]) ->
        {:error, {:bad_request, "inbound_whitelist.restricted must be a boolean"}}

      Map.has_key?(patch, "deny_external") and not is_boolean(patch["deny_external"]) ->
        {:error, {:bad_request, "inbound_whitelist.deny_external must be a boolean"}}

      Map.has_key?(patch, "members") and
          (not is_list(patch["members"]) or length(patch["members"]) > @inbound_whitelist_max or
             not Enum.all?(patch["members"], &provider_user_key?/1)) ->
        {:error,
         {:bad_request,
          "inbound_whitelist.members must be at most #{@inbound_whitelist_max} provider user keys"}}

      Map.has_key?(patch, "add_member") and not provider_user_key?(patch["add_member"]) ->
        {:error, {:bad_request, "inbound_whitelist.add_member must be a provider user key"}}

      Map.has_key?(patch, "remove_member") and not provider_user_key?(patch["remove_member"]) ->
        {:error, {:bad_request, "inbound_whitelist.remove_member must be a provider user key"}}

      Map.has_key?(patch, "departments") and
          not valid_whitelist_departments?(patch["departments"]) ->
        {:error, {:bad_request, "inbound_whitelist.departments is invalid"}}

      Map.has_key?(patch, "add_department") and
          not valid_whitelist_departments?([patch["add_department"]]) ->
        {:error, {:bad_request, "inbound_whitelist.add_department is invalid"}}

      Map.has_key?(patch, "remove_department") and
          not valid_department_ref?(patch["remove_department"]) ->
        {:error, {:bad_request, "inbound_whitelist.remove_department is invalid"}}

      true ->
        :ok
    end
  end

  defp valid_department_ref?(%{"connect_id" => cid, "department_id" => did} = ref)
       when is_binary(cid) and cid != "" and is_binary(did) and did != "" and map_size(ref) == 2,
       do: true

  defp valid_department_ref?(_other), do: false

  defp apply_inbound_whitelist_patch(group, patch) do
    current = if is_map(group["inbound_whitelist"]), do: group["inbound_whitelist"], else: %{}
    restricted = Map.get(patch, "restricted", current["restricted"] == true)
    deny_external = Map.get(patch, "deny_external", current["deny_external"] == true)
    old_members = List.wrap(current["members"])
    old_departments = if is_list(current["departments"]), do: current["departments"], else: []

    with {:ok, members} <- next_members(old_members, patch),
         {:ok, departments} <- next_departments(old_departments, patch) do
      updated =
        %{"restricted" => restricted, "members" => members}
        |> then(&if(deny_external, do: Map.put(&1, "deny_external", true), else: &1))
        |> then(&if(departments == [], do: &1, else: Map.put(&1, "departments", departments)))

      next_group =
        group
        |> Map.put("inbound_whitelist", updated)
        |> prune_revoked_department_principals(old_departments, departments)

      {:ok, next_group}
    end
  end

  defp next_members(_old, %{"members" => members}), do: {:ok, Enum.uniq(members)}

  defp next_members(old, %{"add_member" => key}) do
    cond do
      key in old -> {:ok, old}
      length(old) >= @inbound_whitelist_max -> {:error, :inbound_whitelist_full}
      true -> {:ok, old ++ [key]}
    end
  end

  defp next_members(old, %{"remove_member" => key}), do: {:ok, Enum.reject(old, &(&1 == key))}
  defp next_members(old, _patch), do: {:ok, old}

  defp next_departments(_old, %{"departments" => departments}), do: {:ok, departments}

  defp next_departments(old, %{"add_department" => rule}) do
    key = {rule["connect_id"], rule["department_id"]}
    filtered = Enum.reject(old, &({&1["connect_id"], &1["department_id"]} == key))

    if length(filtered) >= @inbound_whitelist_departments_max do
      {:error, {:bad_request, "at most #{@inbound_whitelist_departments_max} department rules"}}
    else
      {:ok, filtered ++ [rule]}
    end
  end

  defp next_departments(old, %{
         "remove_department" => %{"connect_id" => cid, "department_id" => did}
       }) do
    {:ok, Enum.reject(old, &(&1["connect_id"] == cid and &1["department_id"] == did))}
  end

  defp next_departments(old, _patch), do: {:ok, old}

  defp prune_revoked_department_principals(group, old_depts, []) when old_depts != [] do
    Map.put(group, "department_principals", [])
  end

  defp prune_revoked_department_principals(group, _old_depts, []), do: group

  defp prune_revoked_department_principals(group, old_depts, new_depts) do
    new_by_key =
      Map.new(new_depts, fn r ->
        {{r["connect_id"], r["department_id"]}, r["include_children"]}
      end)

    revoked_connects =
      for old <- old_depts,
          key = {old["connect_id"], old["department_id"]},
          new_inc = Map.get(new_by_key, key, :removed),
          new_inc == :removed or (old["include_children"] == true and new_inc == false),
          into: MapSet.new(),
          do: old["connect_id"]

    if MapSet.size(revoked_connects) == 0 do
      group
    else
      remaining =
        group
        |> Map.get("department_principals", [])
        |> List.wrap()
        |> Enum.reject(fn key ->
          case String.split(to_string(key), "|", parts: 3) do
            ["provider_user", cid, _uid] -> MapSet.member?(revoked_connects, cid)
            _ -> false
          end
        end)

      Map.put(group, "department_principals", remaining)
    end
  end

  defp whitelist_member_kind(group) do
    if group["project_kind"] in [nil, "standard"],
      do: :ok,
      else: {:error, :inbound_whitelist_locked}
  end

  defp put_whitelist_member(group, whitelist, members, key) do
    restricted = is_map(whitelist) and whitelist["restricted"] == true
    deny_external = is_map(whitelist) and whitelist["deny_external"] == true

    departments =
      if is_map(whitelist) and is_list(whitelist["departments"]),
        do: whitelist["departments"],
        else: []

    updated =
      %{"restricted" => restricted, "members" => members ++ [key]}
      |> then(&if(deny_external, do: Map.put(&1, "deny_external", true), else: &1))
      |> then(&if(departments == [], do: &1, else: Map.put(&1, "departments", departments)))

    Map.put(group, "inbound_whitelist", updated)
  end

  @doc "Save the route table only if the editor's original configuration is still current."
  def update_task_model_selection(id, tenant_id, expected, policy) do
    with {:ok, _} <- get(id, tenant_id),
         :ok <- SalixIM.TaskModelSelection.validate(policy) do
      Store.update_record_checked(Keys.ctl_group(id), fn group ->
        cond do
          group["tenant_id"] != tenant_id ->
            {:error, :not_found}

          group["task_model_selection"] != expected ->
            {:error, "Routing changed since this page loaded. Reload the page before saving."}

          true ->
            {:ok, Map.put(group, "task_model_selection", policy)}
        end
      end)
    end
  end

  defp update_group_record(id, attrs) do
    result =
      Store.update_record(Keys.ctl_group(id), fn group ->
        group
        |> Map.merge(attrs)
        |> without_legacy_fields()
      end)

    if match?({:ok, _}, result) and Map.has_key?(attrs, "hidden") do
      _ = PluginCatalogCache.invalidate_group(id)
    end

    result
  end

  def delete(id) do
    with {:ok, group} <- get(id),
         :ok <- ensure_group_unreferenced(id),
         :ok <-
           SalixStore.BrowserStorage.delete_group(group["tenant_id"], id, fn ->
             with :ok <- SalixIM.ProviderConnects.delete_group_im_connects(group["tenant_id"], id),
                  :ok <- SalixAgent.SSH.delete_group_data(id),
                  :ok <- SalixAgent.DeviceSecrets.delete_group_data(id),
                  :ok <- SalixAgent.Tailnet.delete_group_data(id),
                  :ok <- SalixStore.TaskRoutingLearning.delete_group(id),
                  {:ok, _epoch} <-
                    SalixStore.CondensedWorkspaces.purge_group_standing_memories(id),
                  :ok <- SalixAgent.Colab.Account.retire_group_in_tx(group["tenant_id"], id),
                  :ok <-
                    SalixAgent.AppStoreConnect.Account.retire_group_in_tx(group["tenant_id"], id),
                  do: Store.delete_record(Keys.ctl_group(id))
           end) do
      _ = PluginCatalogCache.invalidate_group(id)
      # The Group's live voice calls, phone and WebSocket, end now.
      _ = SalixVoice.revoke_group(id)
      :ok
    end
  end

  def delete(id, tenant_id) do
    with {:ok, _group} <- get(id, tenant_id) do
      delete(id)
    end
  end

  @doc "Ends every live voice call of `group_id` across the cluster."
  @spec revoke_voice(String.t()) :: :ok
  def revoke_voice(group_id) when is_binary(group_id) and group_id != "" do
    _ = SalixVoice.revoke_group(group_id)
    :ok
  end

  def revoke_voice(_group_id), do: :ok

  defp normalize_search_group_ids(attrs, tenant_id, group_id) when is_map(attrs) do
    case Map.fetch(attrs, "search_group_ids") do
      :error ->
        {:ok, attrs}

      {:ok, value} when is_list(value) ->
        if Enum.all?(value, &is_binary/1) do
          ids =
            value
            |> Enum.map(&String.trim/1)
            |> Enum.reject(&(&1 == "" or &1 == group_id))
            |> Enum.uniq()
            |> Enum.sort()

          cond do
            length(ids) > @search_group_ids_max ->
              {:error,
               {:bad_request,
                "search_group_ids accepts at most #{@search_group_ids_max} group ids"}}

            not Enum.all?(ids, &Ids.valid_group_id_for_tenant?(&1, tenant_id)) ->
              {:error,
               {:bad_request, "search_group_ids must belong to the same tenant as this group"}}

            true ->
              {:ok, Map.put(attrs, "search_group_ids", ids)}
          end
        else
          {:error, {:bad_request, "search_group_ids must be a list of group id strings"}}
        end

      {:ok, _invalid} ->
        {:error, {:bad_request, "search_group_ids must be a list of group id strings"}}
    end
  end

  defp validate_group_agent_refs(attrs, tenant_id, group_id) do
    case attrs["router_agent_id"] do
      nil ->
        :ok

      "" ->
        :ok

      agent_id when is_binary(agent_id) ->
        case SalixAgent.Control.get(agent_id, tenant_id) do
          {:ok, agent} ->
            cond do
              agent["group_id"] != group_id or
                  not Ids.valid_agent_id_for_group?(agent_id, group_id) ->
                {:error, {:bad_request, "router_agent_id must belong to this group"}}

              agent["role"] != "router" ->
                {:error, {:bad_request, "router_agent_id must reference a router agent"}}

              true ->
                :ok
            end

          {:error, :not_found} ->
            {:error, {:bad_request, "router_agent_id not found"}}

          {:error, reason} ->
            {:error, reason}
        end

      _other ->
        {:error, {:bad_request, "router_agent_id must be a string"}}
    end
  end

  defp ensure_group_unreferenced(group_id) do
    tenant_id = Ids.tenant_id_from_group!(group_id)

    with {:ok, refs} <-
           count_agent_references(%{tenant_id: tenant_id, group_id: group_id}, nil, 0) do
      if refs == 0,
        do: :ok,
        else: {:error, {:conflict, "agent group is referenced by agents: #{refs} agent(s)"}}
    end
  end

  defp count_agent_references(scope, cursor, count) do
    with {:ok, %{items: agents, next: next}} <-
           SalixStore.AgentPGStore.page_configs(scope, limit: 500, cursor: cursor) do
      count = count + Enum.count(agents, &(not Map.has_key?(&1, "archived_at")))
      if is_nil(next), do: {:ok, count}, else: count_agent_references(scope, next, count)
    end
  end

  defp visible_group?(group), do: group["hidden"] != true

  defp create_generated(_attrs, _tenant_id, 0), do: {:error, :id_collision}

  defp create_generated(attrs, tenant_id, attempts) do
    case create_once(attrs, tenant_id, Ids.new_group_id(tenant_id)) do
      {:error, :exists} -> create_generated(attrs, tenant_id, attempts - 1)
      result -> result
    end
  rescue
    ArgumentError -> {:error, {:bad_request, "invalid tenant_id"}}
  end

  defp create_once(attrs, tenant_id, group_id) do
    with {:ok, _tenant} <- Tenants.get(tenant_id),
         {:ok, attrs} <- normalize_create_attrs(attrs),
         :ok <- validate_memory_ask_worker_enabled(attrs),
         :ok <- validate_control_command_vfs_enabled(attrs),
         :ok <- validate_boolean(attrs, "condensed_workspace_enabled"),
         :ok <- validate_project_kind(attrs),
         :ok <- validate_inbound_whitelist(attrs, attrs["project_kind"]),
         :ok <- validate_lead_principals(attrs),
         :ok <- validate_memory_writers(attrs),
         :ok <- validate_boolean(attrs, "strict_governance"),
         :ok <- validate_lead_user_ids(attrs),
         :ok <- validate_description(attrs),
         :ok <- validate_boolean(attrs, "operator"),
         :ok <- SalixIM.TaskModelSelection.validate(attrs["task_model_selection"]),
         :ok <- validate_group_agent_refs(attrs, tenant_id, group_id),
         {:ok, attrs} <- normalize_search_group_ids(attrs, tenant_id, group_id) do
      rec =
        %{
          "group_id" => group_id,
          "tenant_id" => tenant_id,
          "name" => attrs["name"] || "Workspace",
          "created_at" => Store.now(),
          "router_conversation_id" => Ids.new_conversation_id(),
          "memory_ask_worker_enabled" => attrs["memory_ask_worker_enabled"] == true,
          "control_command_vfs_enabled" => attrs["control_command_vfs_enabled"] == true,
          "condensed_workspace_enabled" => attrs["condensed_workspace_enabled"] == true
        }
        |> put_cloud_vm_retired()
        |> Store.put_optional("task_model_selection", attrs["task_model_selection"])
        |> Store.put_optional("purpose", attrs["purpose"])
        |> Store.put_optional("hidden", attrs["hidden"])
        |> Store.put_optional("router_agent_id", attrs["router_agent_id"])
        |> Store.put_optional("billing_owner", attrs["billing_owner"])
        |> Map.put(
          "agent_management_owner",
          if(get_in(attrs, ["billing_owner", "surface"]) == "bridge", do: "bridge", else: "salix")
        )
        |> Store.put_optional("search_group_ids", attrs["search_group_ids"])
        |> Store.put_optional("project_kind", attrs["project_kind"])
        |> Store.put_optional("lead_principals", attrs["lead_principals"])
        |> Store.put_optional("memory_writers", attrs["memory_writers"])
        |> Store.put_optional("strict_governance", attrs["strict_governance"])
        |> put_inbound_whitelist(attrs)

      Store.put_new(Keys.ctl_group(group_id), rec)
    end
  end

  defp ensure_preallocated(attrs, tenant_id, group_id) do
    case create_once(attrs, tenant_id, group_id) do
      {:ok, _group} = result ->
        result

      {:error, :exists} ->
        finish_preallocated_group(tenant_id, group_id)

      {:error, {:ambiguous, _}} ->
        finish_preallocated_group(tenant_id, group_id)

      {:error, _} = error ->
        error
    end
  end

  defp finish_preallocated_group(tenant_id, group_id) do
    with {:ok, %{"tenant_id" => ^tenant_id} = group} <- get(group_id) do
      {:ok, group}
    else
      {:error, :not_found} -> {:error, :unavailable}
      _ -> {:error, :unavailable}
    end
  end

  defp normalize_create_attrs(attrs), do: normalize_attrs(attrs, "create")
  defp normalize_update_attrs(attrs), do: normalize_attrs(attrs, "update")

  # Keep new nodes safe during a rolling deployment even if an older node writes
  # the retired field after the release migration has scanned this record.
  defp without_legacy_fields(group) do
    group
    |> Map.delete("home_agent_id")
    |> Map.put_new("memory_ask_worker_enabled", false)
    |> Map.put_new("control_command_vfs_enabled", false)
    |> Map.put_new("condensed_workspace_enabled", false)
    |> Map.delete("cloud_vm_enabled")
    |> Map.delete("owner_emails")
    |> keep_supervisors()
  end

  defp keep_supervisors(%{"ifc" => %{"supervisors" => keys}} = group) when is_list(keys),
    do: Map.put(group, "ifc", %{"supervisors" => keys})

  defp keep_supervisors(group), do: Map.delete(group, "ifc")

  # A Group created where sandboxes are set up never has a Cloud VM: a sandbox
  # of each Task's own takes its place (`SalixAgent.Sandboxes.cloud_vm_retired?/1`).
  # Groups created before keep theirs until the cutover release retires it.
  defp put_cloud_vm_retired(rec) do
    if SalixAgent.Sandboxes.enabled?(),
      do: Map.put(rec, SalixAgent.Sandboxes.field(), true),
      else: rec
  end

  defp validate_memory_writers(attrs) do
    case Map.fetch(attrs, "memory_writers") do
      :error ->
        :ok

      {:ok, %{"restricted" => restricted, "writers" => writers} = settings}
      when is_boolean(restricted) and is_list(writers) and map_size(settings) == 2 and
             length(writers) <= @memory_writers_max ->
        if Enum.all?(writers, &provider_user_key?/1),
          do: :ok,
          else: {:error, {:bad_request, "memory_writers.writers must be provider user keys"}}

      {:ok, _invalid} ->
        {:error,
         {:bad_request,
          "memory_writers must be {restricted: boolean, writers: at most #{@memory_writers_max} provider user keys}"}}
    end
  end

  # A `"cxo"` Group is created locked, with the members the owner sync writes
  # later; any other Group keeps the whitelist it is created with, if any.
  defp put_inbound_whitelist(rec, %{"project_kind" => "cxo"} = attrs) do
    members = get_in(attrs, ["inbound_whitelist", "members"]) || []
    Map.put(rec, "inbound_whitelist", %{"restricted" => true, "members" => members})
  end

  defp put_inbound_whitelist(rec, attrs),
    do: Store.put_optional(rec, "inbound_whitelist", attrs["inbound_whitelist"])

  defp validate_inbound_whitelist(attrs, project_kind) do
    case Map.fetch(attrs, "inbound_whitelist") do
      :error ->
        :ok

      {:ok, %{"restricted" => restricted, "members" => members} = settings}
      when is_boolean(restricted) and is_list(members) and
             length(members) <= @inbound_whitelist_max ->
        extra_keys =
          Map.keys(settings) -- ["restricted", "members", "deny_external", "departments"]

        deny_external = Map.get(settings, "deny_external", false)
        departments = Map.get(settings, "departments", [])

        cond do
          extra_keys != [] or not is_boolean(deny_external) or
              not valid_whitelist_departments?(departments) ->
            {:error,
             {:bad_request,
              "inbound_whitelist must be {restricted: boolean, members: at most #{@inbound_whitelist_max} provider user keys, deny_external?: boolean, departments?: at most #{@inbound_whitelist_departments_max} department rules}"}}

          not Enum.all?(members, &provider_user_key?/1) ->
            {:error, {:bad_request, "inbound_whitelist.members must be provider user keys"}}

          project_kind == "cxo" and restricted != true ->
            {:error, {:bad_request, "inbound_whitelist of a cxo group is always restricted"}}

          true ->
            :ok
        end

      {:ok, _invalid} ->
        {:error,
         {:bad_request,
          "inbound_whitelist must be {restricted: boolean, members: at most #{@inbound_whitelist_max} provider user keys, deny_external?: boolean, departments?: at most #{@inbound_whitelist_departments_max} department rules}"}}
    end
  end

  defp valid_whitelist_departments?(departments)
       when is_list(departments) and length(departments) <= @inbound_whitelist_departments_max do
    Enum.all?(departments, fn
      %{
        "connect_id" => connect_id,
        "department_id" => department_id,
        "include_children" => include_children
      } = entry
      when is_binary(connect_id) and connect_id != "" and is_binary(department_id) and
             department_id != "" and is_boolean(include_children) ->
        map_size(entry) == 3

      _other ->
        false
    end)
  end

  defp valid_whitelist_departments?(_other), do: false

  defp validate_department_principals(attrs) do
    case Map.fetch(attrs, "department_principals") do
      :error ->
        :ok

      {:ok, keys} when is_list(keys) and length(keys) <= @department_principals_max ->
        if Enum.all?(keys, &provider_user_key?/1),
          do: :ok,
          else: {:error, {:bad_request, "department_principals must be provider user keys"}}

      {:ok, _invalid} ->
        {:error,
         {:bad_request,
          "department_principals must be at most #{@department_principals_max} provider user keys"}}
    end
  end

  defp validate_inbound_sync(attrs) do
    case Map.fetch(attrs, "inbound_sync") do
      :error ->
        :ok

      {:ok,
       %{
         "synced_at" => synced_at,
         "unresolved" => unresolved,
         "truncated" => truncated,
         "departments" => departments
       } = sync}
      when map_size(sync) == 4 and is_integer(synced_at) and is_integer(unresolved) and
             unresolved >= 0 and is_boolean(truncated) and is_list(departments) and
             length(departments) <= @inbound_whitelist_departments_max ->
        if Enum.all?(departments, &valid_department_sync?/1),
          do: :ok,
          else: {:error, {:bad_request, "invalid inbound_sync.departments entry"}}

      {:ok, _invalid} ->
        {:error,
         {:bad_request,
          "inbound_sync must be {synced_at, unresolved, truncated, departments: at most #{@inbound_whitelist_departments_max}}"}}
    end
  end

  defp valid_department_sync?(
         %{
           "connect_id" => connect_id,
           "department_id" => department_id,
           "count" => count,
           "status" => status,
           "reason" => reason
         } = entry
       )
       when is_binary(connect_id) and connect_id != "" and is_binary(department_id) and
              department_id != "" and is_integer(count) and count >= 0 and
              status in @inbound_sync_statuses and is_binary(reason) and
              byte_size(reason) <= 200,
       do: map_size(entry) == 5

  defp valid_department_sync?(_entry), do: false

  # What the Group is for, in words group triage reads (`SalixIM.GroupTriage`).
  defp validate_description(attrs) do
    case Map.fetch(attrs, "description") do
      :error ->
        :ok

      {:ok, text} when is_binary(text) and byte_size(text) <= @description_max ->
        :ok

      {:ok, _invalid} ->
        {:error, {:bad_request, "description must be text of at most #{@description_max} bytes"}}
    end
  end

  defp validate_lead_user_ids(attrs) do
    case Map.fetch(attrs, "lead_user_ids") do
      :error ->
        :ok

      {:ok, ids} when is_list(ids) and length(ids) <= @lead_principals_max ->
        if Enum.all?(ids, &(is_binary(&1) and &1 != "" and not String.contains?(&1, "|"))),
          do: :ok,
          else: {:error, {:bad_request, "lead_user_ids must be user ids"}}

      {:ok, _invalid} ->
        {:error, {:bad_request, "lead_user_ids must be at most #{@lead_principals_max} user ids"}}
    end
  end

  defp validate_lead_principals(attrs) do
    case Map.fetch(attrs, "lead_principals") do
      :error ->
        :ok

      {:ok, keys} when is_list(keys) and length(keys) <= @lead_principals_max ->
        if Enum.all?(keys, &provider_user_key?/1),
          do: :ok,
          else: {:error, {:bad_request, "lead_principals must be provider user keys"}}

      {:ok, _invalid} ->
        {:error,
         {:bad_request,
          "lead_principals must be at most #{@lead_principals_max} provider user keys"}}
    end
  end

  defp validate_supervisors(attrs) do
    case Map.fetch(attrs, "ifc") do
      :error ->
        :ok

      {:ok, %{"supervisors" => keys} = settings}
      when is_list(keys) and map_size(settings) == 1 and length(keys) <= @supervisors_max ->
        if Enum.all?(keys, &provider_user_key?/1),
          do: :ok,
          else: {:error, {:bad_request, "ifc.supervisors must be provider user keys"}}

      {:ok, _invalid} ->
        {:error,
         {:bad_request,
          "ifc must be {supervisors: at most #{@supervisors_max} provider user keys}"}}
    end
  end

  defp provider_user_key?(key),
    do: match?({:ok, {:provider_user, _, _}}, SalixAgent.Principal.decode(key))

  defp validate_memory_ask_worker_enabled(attrs) do
    case Map.fetch(attrs, "memory_ask_worker_enabled") do
      :error -> :ok
      {:ok, enabled} when is_boolean(enabled) -> :ok
      {:ok, _value} -> {:error, {:bad_request, "memory_ask_worker_enabled must be a boolean"}}
    end
  end

  defp validate_control_command_vfs_enabled(attrs) do
    case Map.fetch(attrs, "control_command_vfs_enabled") do
      :error -> :ok
      {:ok, enabled} when is_boolean(enabled) -> :ok
      {:ok, _value} -> {:error, {:bad_request, "control_command_vfs_enabled must be a boolean"}}
    end
  end

  defp validate_boolean(attrs, field) do
    case Map.fetch(attrs, field) do
      :error -> :ok
      {:ok, enabled} when is_boolean(enabled) -> :ok
      {:ok, _value} -> {:error, {:bad_request, "#{field} must be a boolean"}}
    end
  end

  defp normalize_attrs(attrs, operation) do
    # BridgeForTeams outbox rows written before the owner email tool was
    # removed still carry `owner_emails`; nothing reads it any more.
    attrs = attrs |> stringify_keys() |> Map.delete("owner_emails")

    writable =
      if operation == "create",
        do: @writable_fields ++ @create_only_fields,
        else: @writable_fields

    unknown = Map.keys(attrs) -- writable
    immutable = Enum.filter(unknown, &(&1 in @create_only_fields))

    cond do
      unknown == [] ->
        {:ok, attrs}

      operation == "update" and unknown == immutable ->
        {:error, {:bad_request, Enum.join(immutable, ", ") <> " is immutable"}}

      true ->
        {:error,
         {:bad_request, "unsupported group #{operation} fields: " <> Enum.join(unknown, ", ")}}
    end
  end

  defp validate_project_kind(attrs) do
    case Map.fetch(attrs, "project_kind") do
      :error ->
        :ok

      {:ok, kind} ->
        if kind in SalixIM.LarkSuiteInboundGate.known_kinds(),
          do: :ok,
          else:
            {:error,
             {:bad_request,
              "project_kind must be one of: " <>
                Enum.join(SalixIM.LarkSuiteInboundGate.known_kinds(), ", ")}}
    end
  end

  defp valid_record?(
         group_id,
         %{"group_id" => group_id, "tenant_id" => tenant_id} = group
       ),
       do:
         Ids.valid_group_id_for_tenant?(group_id, tenant_id) and
           Store.present?(group["router_conversation_id"])

  defp valid_record?(_group_id, _record), do: false

  defp stringify_keys(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
