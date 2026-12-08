defmodule BridgeForTeams.MemoryWriters do
  @moduledoc """
  Org-scoped product boundary over who may make an Agent Swarm's assistant
  change its memory (`memory_writers` on the Salix Group record).

  `SalixIM.MemoryWriters` reads the setting; this module owns the two things
  Salix cannot know: **which org a group belongs to**, and **who may change
  it**. Every call starts from an org, the user asking and a project, and
  resolves the project's Salix group inside that org before it reaches Salix,
  so a forged group id in a form post cannot become a cross-organization
  write. The user must be the project's admin (`Memberships.project_role/2`),
  so an org admin cannot read or change a `"cxo"` project's. A `"privacy"`
  project has no data policy: its bot keeps no memory, searches nothing and
  takes no inbound whitelist, so it is not found for anyone, its owner
  included. The write goes through the group control API
  (`Salix.Control.Groups`), which validates it.

  The inbound whitelist (`set_inbound_whitelist/5`) says who may reach the
  Swarm's Router through its Feishu and Lark connects
  (`SalixIM.LarkSuiteInboundGate`). A `"cxo"` project's is always on and holds
  the Organization owners only (`BridgeForTeams.InboundPrincipals`): the owner
  can read it here but not change it (`{:error, :inbound_whitelist_locked}`).
  """

  require Logger

  alias BridgeForTeams.Schema.Organization
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.{Memberships, Orgs, Projects}

  @type result :: {:ok, term()} | {:error, term()}

  @doc """
  Who may change memory in one project, its inbound whitelist and lead
  principals, and its chat connects. `"project_kind"` says whether the
  whitelist is the locked one of a `"cxo"` project.
  """
  @spec overview(Organization.t() | String.t(), Ecto.UUID.t(), String.t()) :: result()
  def overview(org, user_id, project_id) do
    with {:ok, tenant_id, project} <- project_scope(org, user_id, project_id),
         {:ok, overview} <- client().memory_writers_overview(tenant_id, project.salix_group_id) do
      {:ok, Map.put(overview, "project_kind", project.kind)}
    end
  end

  @doc """
  Says who may reach a `"standard"` project's Router through its Feishu and
  Lark connects. While `restricted` is false anyone may; while it is true only
  the people in `members` and the project's lead principals. Optional
  `deny_external: true` blocks actors from external tenants before the
  whitelist runs (omitting it preserves the current setting). Each entry names
  one of this Group's connects and a provider user id in it. The list is kept
  when the switch is off. A `"cxo"` project's is
  `{:error, :inbound_whitelist_locked}`.
  """
  @spec set_inbound_whitelist(
          Organization.t() | String.t(),
          Ecto.UUID.t(),
          String.t(),
          term(),
          term(),
          keyword()
        ) :: result()
  def set_inbound_whitelist(org, user_id, project_id, restricted, members, opts \\ [])

  def set_inbound_whitelist(org, user_id, project_id, restricted, members, opts)
      when is_boolean(restricted) and is_list(members) and is_list(opts) do
    changes =
      %{"restricted" => restricted, "members" => members}
      |> then(fn acc ->
        case Keyword.fetch(opts, :deny_external) do
          {:ok, value} -> Map.put(acc, "deny_external", value)
          :error -> acc
        end
      end)
      |> then(fn acc ->
        case Keyword.fetch(opts, :departments) do
          {:ok, value} -> Map.put(acc, "departments", value)
          :error -> acc
        end
      end)

    patch_inbound_whitelist(org, user_id, project_id, changes, Keyword.take(opts, [:actor_label]))
  end

  def set_inbound_whitelist(_org, _user_id, _project_id, _restricted, _members, _opts),
    do: {:error, :invalid_principal}

  @doc """
  Atomically patches one or more fields of a `"standard"` project's inbound
  whitelist (`restricted`, `deny_external`, `members`, `departments`,
  `add_member`, `remove_member`, `add_department`, `remove_department`),
  preserving untouched fields so concurrent admin edits and whitelist-card
  approvals do not overwrite each other. Enqueues `InboundPrincipals` sync
  strictly *after* the Group write succeeds and records the audit trail via
  `BridgeForTeams.InboundAccessAudit`.
  """
  @spec patch_inbound_whitelist(
          Organization.t() | String.t(),
          Ecto.UUID.t(),
          String.t(),
          map(),
          keyword()
        ) :: result()
  def patch_inbound_whitelist(org, user_id, project_id, changes, opts \\ [])

  def patch_inbound_whitelist(org, user_id, project_id, changes, opts)
      when is_map(changes) and is_list(opts) do
    with {:ok, tenant_id, project} <- project_scope(org, user_id, project_id),
         :ok <- whitelist_editable(project),
         {:ok, overview} <- client().memory_writers_overview(tenant_id, project.salix_group_id),
         connects = MapSet.new(overview["connects"] || [], & &1["connect_id"]),
         lark_connects = lark_suite_connect_ids(overview["connects"] || []),
         {:ok, patch} <- build_whitelist_patch(changes, connects, lark_connects),
         {:ok, updated} <-
           write_whitelist_patch(project.salix_group_id, tenant_id, overview, patch) do
      before_wl =
        case overview["inbound_whitelist"] do
          %{} = map -> map
          _ -> %{}
        end

      after_wl =
        case updated do
          %{"inbound_whitelist" => %{} = map} -> map
          _ -> projected_whitelist(before_wl, patch)
        end

      BridgeForTeams.InboundAccessAudit.policy_changed(
        project,
        %{user_id: user_id, label: Keyword.get(opts, :actor_label)},
        before_wl,
        after_wl
      )

      if should_sync_inbound_principals?(overview, patch) do
        sync_leads(project)
      end

      {:ok, updated}
    end
  end

  def patch_inbound_whitelist(_org, _user_id, _project_id, _changes, _opts),
    do: {:error, :invalid_principal}

  defp build_whitelist_patch(changes, connects, lark_connects) when map_size(changes) > 0 do
    allowed =
      ~w(restricted deny_external members add_member remove_member departments add_department remove_department)

    if Map.keys(changes) -- allowed != [] do
      {:error, {:bad_request, "unknown inbound_whitelist fields"}}
    else
      Enum.reduce_while(changes, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
        case validate_patch_entry(key, value, connects, lark_connects) do
          {:ok, normalized} -> {:cont, {:ok, Map.put(acc, key, normalized)}}
          {:error, _reason} = error -> {:halt, error}
        end
      end)
    end
  end

  defp build_whitelist_patch(_empty, _connects, _lark_connects),
    do: {:error, :invalid_principal}

  defp validate_patch_entry("restricted", value, _connects, _lark) when is_boolean(value),
    do: {:ok, value}

  defp validate_patch_entry("restricted", _value, _connects, _lark),
    do: {:error, :invalid_principal}

  defp validate_patch_entry("deny_external", value, _connects, _lark) when is_boolean(value),
    do: {:ok, value}

  defp validate_patch_entry("deny_external", _value, _connects, _lark),
    do: {:error, {:bad_request, "inbound_whitelist.deny_external must be a boolean"}}

  defp validate_patch_entry("members", value, connects, _lark) when is_list(value),
    do: writer_keys(value, connects)

  defp validate_patch_entry("members", _value, _connects, _lark),
    do: {:error, :invalid_principal}

  defp validate_patch_entry("add_member", value, connects, _lark) when is_map(value) do
    case writer_keys([value], connects) do
      {:ok, [key]} -> {:ok, key}
      {:error, _} = error -> error
    end
  end

  defp validate_patch_entry("add_member", _value, _connects, _lark),
    do: {:error, :invalid_principal}

  defp validate_patch_entry("remove_member", %{} = value, _connects, _lark) do
    # Allow removing a member even if their connect was disconnected.
    with {:ok, connect_id} <- present(value["connect_id"], :invalid_principal),
         {:ok, member_id} <- present(value["id"], :invalid_principal),
         false <- String.contains?(connect_id <> member_id, "|") do
      {:ok, "provider_user|#{connect_id}|#{member_id}"}
    else
      _ -> {:error, :invalid_principal}
    end
  end

  defp validate_patch_entry("remove_member", _value, _connects, _lark),
    do: {:error, :invalid_principal}

  defp validate_patch_entry("departments", value, _connects, lark) when is_list(value),
    do: department_rules(value, lark)

  defp validate_patch_entry("departments", _value, _connects, _lark),
    do: {:error, {:bad_request, "inbound_whitelist.departments must be a list"}}

  defp validate_patch_entry("add_department", value, _connects, lark) when is_map(value) do
    case department_rules([value], lark) do
      {:ok, [rule]} -> {:ok, rule}
      {:error, _} = error -> error
    end
  end

  defp validate_patch_entry("add_department", _value, _connects, _lark),
    do: {:error, {:bad_request, "invalid inbound_whitelist.add_department entry"}}

  defp validate_patch_entry("remove_department", %{} = value, _connects, _lark) do
    # Allow removing a department rule even if its connect was disconnected.
    with {:ok, connect_id} <- present(value["connect_id"], :invalid_department_rule),
         {:ok, department_id} <- present(value["department_id"], :invalid_department_rule) do
      {:ok, %{"connect_id" => connect_id, "department_id" => department_id}}
    else
      _ -> {:error, {:bad_request, "invalid inbound_whitelist.remove_department entry"}}
    end
  end

  defp validate_patch_entry("remove_department", _value, _connects, _lark),
    do: {:error, {:bad_request, "invalid inbound_whitelist.remove_department entry"}}

  defp write_whitelist_patch(group_id, tenant_id, overview, patch) do
    case Client.call_optional(:patch_group_inbound_whitelist, [group_id, tenant_id, patch]) do
      {:ok, result} ->
        {:ok, result}

      :ok ->
        {:ok, :updated}

      {:error, reason} when reason in [:unsupported, :not_implemented, :undef] ->
        fallback_update_whitelist(group_id, tenant_id, overview, patch)

      {:error, {:error, :undef}} ->
        fallback_update_whitelist(group_id, tenant_id, overview, patch)

      {:error, _reason} = error ->
        error
    end
  end

  defp fallback_update_whitelist(group_id, tenant_id, overview, patch) do
    current =
      case overview["inbound_whitelist"] do
        %{} = map -> map
        _ -> %{}
      end

    old_depts =
      if is_list(current["departments"]),
        do: Enum.filter(current["departments"], &is_map/1),
        else: []

    payload = projected_whitelist(current, patch)
    departments = Map.get(payload, "departments", [])
    attrs = %{"inbound_whitelist" => payload}

    attrs =
      if departments == [] and old_depts != [],
        do: Map.put(attrs, "department_principals", []),
        else: attrs

    case client().update_group(group_id, tenant_id, attrs) do
      {:ok, result} -> {:ok, result}
      :ok -> {:ok, :updated}
      {:error, _reason} = error -> error
    end
  end

  defp projected_whitelist(current, patch) do
    restricted = Map.get(patch, "restricted", current["restricted"] == true)
    deny_external = Map.get(patch, "deny_external", current["deny_external"] == true)
    old_members = List.wrap(current["members"])

    old_depts =
      if is_list(current["departments"]),
        do: Enum.filter(current["departments"], &is_map/1),
        else: []

    members =
      cond do
        Map.has_key?(patch, "members") ->
          patch["members"]

        Map.has_key?(patch, "add_member") ->
          Enum.uniq(old_members ++ [patch["add_member"]])

        Map.has_key?(patch, "remove_member") ->
          Enum.reject(old_members, &(&1 == patch["remove_member"]))

        true ->
          old_members
      end

    departments =
      cond do
        Map.has_key?(patch, "departments") ->
          patch["departments"]

        Map.has_key?(patch, "add_department") ->
          rule = patch["add_department"]
          key = {rule["connect_id"], rule["department_id"]}
          Enum.reject(old_depts, &({&1["connect_id"], &1["department_id"]} == key)) ++ [rule]

        Map.has_key?(patch, "remove_department") ->
          ref = patch["remove_department"]

          Enum.reject(
            old_depts,
            &(&1["connect_id"] == ref["connect_id"] and
                &1["department_id"] == ref["department_id"])
          )

        true ->
          old_depts
      end

    %{"restricted" => restricted, "members" => members}
    |> then(&if(deny_external, do: Map.put(&1, "deny_external", true), else: &1))
    |> then(&if(departments == [], do: &1, else: Map.put(&1, "departments", departments)))
  end

  defp should_sync_inbound_principals?(overview, patch) do
    restricted_after =
      Map.get(patch, "restricted", get_in(overview, ["inbound_whitelist", "restricted"]) == true)

    dept_touched? =
      Enum.any?(~w(departments add_department remove_department), &Map.has_key?(patch, &1))

    existing_depts? =
      case get_in(overview, ["inbound_whitelist", "departments"]) do
        [_ | _] -> true
        _ -> false
      end

    restricted_after or dept_touched? or existing_depts?
  end

  defp department_rules(list, lark_connects) do
    list
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      with %{} <- entry,
           {:ok, connect_id} <- present(entry["connect_id"], :invalid_department_rule),
           true <- MapSet.member?(lark_connects, connect_id),
           {:ok, department_id} <- present(entry["department_id"], :invalid_department_rule),
           include_children = Map.get(entry, "include_children", true),
           true <- is_boolean(include_children) do
        rule = %{
          "connect_id" => connect_id,
          "department_id" => department_id,
          "include_children" => include_children
        }

        {:cont, {:ok, [rule | acc]}}
      else
        _invalid ->
          {:halt, {:error, {:bad_request, "invalid inbound_whitelist.departments entry"}}}
      end
    end)
    |> case do
      {:ok, rules} ->
        unique =
          rules
          |> Enum.reverse()
          |> Enum.uniq_by(&{&1["connect_id"], &1["department_id"]})

        if length(unique) <= 50,
          do: {:ok, unique},
          else: {:error, {:bad_request, "at most 50 department rules"}}

      error ->
        error
    end
  end

  defp lark_suite_connect_ids(connects) do
    for %{"connect_id" => id, "provider" => provider} <- connects,
        is_binary(id) and id != "" and provider in ["feishu", "lark"],
        into: MapSet.new(),
        do: id
  end

  @doc """
  The Swarm's recent refused or only observed Feishu and Lark events,
  metadata only (`SalixIM.LarkSuiteInboundBlocks`). Only an Organization
  owner or admin who is the Swarm's admin may read them; anyone else gets
  `{:error, :project_not_found}`.
  """
  @spec recent_blocks(Organization.t() | String.t(), Ecto.UUID.t(), String.t()) :: result()
  def recent_blocks(org, user_id, project_id),
    do: owner_read(org, user_id, project_id, :data_policy_recent_blocks)

  @doc """
  The Swarm's whitelist requests still waiting for a lead, with their grade
  (`SalixIM.LarkSuiteWhitelistRequests.pending/1`), for the same readers as
  `recent_blocks/3`.
  """
  @spec pending_requests(Organization.t() | String.t(), Ecto.UUID.t(), String.t()) :: result()
  def pending_requests(org, user_id, project_id),
    do: owner_read(org, user_id, project_id, :data_policy_pending_requests)

  # A read only an Organization owner or admin who is the Swarm's admin makes.
  defp owner_read(org, user_id, project_id, call) do
    with {:ok, tenant_id, project} <- project_scope(org, user_id, project_id),
         {:ok, role} when role in ["owner", "admin"] <-
           Memberships.org_role(project.org_id, user_id) do
      Client.call_optional(call, [tenant_id, project.salix_group_id])
    else
      {:ok, _role} -> {:error, :project_not_found}
      {:error, :not_found} -> {:error, :project_not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Says who may make the assistant change its memory. While `restricted` is
  false anyone may; while it is true only the people in `writers`. Each entry
  names one of this Group's connects and a provider user id in it. The list is
  kept when the switch is off.
  """
  @spec set(Organization.t() | String.t(), Ecto.UUID.t(), String.t(), term(), term()) ::
          result()
  def set(org, user_id, project_id, restricted, writers)
      when is_boolean(restricted) and is_list(writers) do
    with {:ok, tenant_id, group_id} <- scope(org, user_id, project_id),
         {:ok, overview} <- client().memory_writers_overview(tenant_id, group_id),
         connects = MapSet.new(overview["connects"] || [], & &1["connect_id"]),
         {:ok, keys} <- writer_keys(writers, connects) do
      client().update_group(group_id, tenant_id, %{
        "memory_writers" => %{"restricted" => restricted, "writers" => keys}
      })
    end
  end

  def set(_org, _user_id, _project_id, _restricted, _writers),
    do: {:error, :invalid_principal}

  @doc """
  Names the Group's supervisors: the provider users who may have its agents
  search other Agent Swarms. The list replaces the stored one. Each entry
  names one of this Group's connects and a provider user id in it.
  """
  @spec set_supervisors(Organization.t() | String.t(), Ecto.UUID.t(), String.t(), term()) ::
          result()
  def set_supervisors(org, user_id, project_id, supervisors) when is_list(supervisors) do
    with {:ok, tenant_id, group_id} <- scope(org, user_id, project_id),
         {:ok, overview} <- client().memory_writers_overview(tenant_id, group_id),
         connects = MapSet.new(overview["connects"] || [], & &1["connect_id"]),
         {:ok, keys} <- writer_keys(supervisors, connects) do
      # The Group record keeps the setting under its historical key.
      client().update_group(group_id, tenant_id, %{"ifc" => %{"supervisors" => keys}})
    end
  end

  def set_supervisors(_org, _user_id, _project_id, _supervisors),
    do: {:error, :invalid_principal}

  @doc "People of one connect whose name, email or id matches `query`."
  def people(org, user_id, project_id, connect_id, query) do
    with {:ok, tenant_id, group_id} <- scope(org, user_id, project_id),
         {:ok, connect_id} <- present(connect_id, :connect_not_found),
         {:ok, query} <- present(query, :invalid_query) do
      client().data_policy_people(tenant_id, group_id, connect_id, query)
    end
  end

  @doc "Names and emails of up to 50 ids of one connect."
  def describe_people(org, user_id, project_id, connect_id, ids) when is_list(ids) do
    with {:ok, tenant_id, group_id} <- scope(org, user_id, project_id),
         {:ok, connect_id} <- present(connect_id, :connect_not_found) do
      client().data_policy_describe_people(tenant_id, group_id, connect_id, Enum.take(ids, 50))
    end
  end

  @doc "Departments visible in one Feishu or Lark connect's Contacts data range."
  def departments(org, user_id, project_id, connect_id) do
    with {:ok, tenant_id, group_id} <- scope(org, user_id, project_id),
         {:ok, connect_id} <- present(connect_id, :connect_not_found) do
      Client.call_optional(:data_policy_departments, [tenant_id, group_id, connect_id])
    end
  end

  # Each writer or supervisor must be a user of one of this Group's own connects.
  defp writer_keys(writers, connects) do
    writers
    |> Enum.reduce_while({:ok, []}, fn writer, {:ok, keys} ->
      with %{} <- writer,
           {:ok, connect_id} <- present(writer["connect_id"], :invalid_principal),
           true <- MapSet.member?(connects, connect_id),
           {:ok, user_id} <- present(writer["id"], :invalid_principal),
           false <- String.contains?(connect_id <> user_id, "|") do
        {:cont, {:ok, ["provider_user|#{connect_id}|#{user_id}" | keys]}}
      else
        _invalid -> {:halt, {:error, :invalid_principal}}
      end
    end)
    |> case do
      {:ok, keys} -> {:ok, keys |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp sync_leads(project) do
    with {:error, reason} <- BridgeForTeams.InboundPrincipals.enqueue(project.id) do
      Logger.warning("memory_writers_inbound_sync_enqueue_failed", reason: inspect(reason))
    end
  end

  # Only the CFT owner sync writes a `"cxo"` project's whitelist.
  defp whitelist_editable(%{kind: "standard"}), do: :ok
  defp whitelist_editable(_project), do: {:error, :inbound_whitelist_locked}

  # A project id the caller supplied becomes a group id only if this org owns
  # that project and the user is its admin.
  defp scope(org, user_id, project_id) do
    with {:ok, tenant_id, project} <- project_scope(org, user_id, project_id),
         do: {:ok, tenant_id, project.salix_group_id}
  end

  defp project_scope(org, user_id, project_id) do
    with {:ok, %Organization{} = org} <- fetch_org(org),
         {:ok, tenant_id} <- tenant_id(org),
         {:ok, project} <- project(org, user_id, project_id) do
      {:ok, tenant_id, project}
    end
  end

  defp project(org, user_id, project_id) do
    with {:ok, _uuid} <- Ecto.UUID.cast(project_id),
         {:ok, project} <- Projects.get_project(project_id),
         true <- project.org_id == org.id and is_nil(project.archived_at),
         true <- project.kind != "privacy",
         {:ok, "admin"} <- Memberships.project_role(project.id, user_id),
         true <- present?(project.salix_group_id) do
      {:ok, project}
    else
      _ -> {:error, :project_not_found}
    end
  end

  defp fetch_org(%Organization{} = org), do: {:ok, org}
  defp fetch_org(org_id) when is_binary(org_id), do: Orgs.get_org(org_id)
  defp fetch_org(_org), do: {:error, :not_found}

  defp tenant_id(%Organization{salix_tenant_id: tenant_id}) do
    if present?(tenant_id), do: {:ok, tenant_id}, else: {:error, :tenant_not_ready}
  end

  defp present(value, error) do
    if present?(value), do: {:ok, String.trim(value)}, else: {:error, error}
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp client, do: Client.impl()
end
