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
    with {:ok, tenant_id, project} <- project_scope(org, user_id, project_id),
         :ok <- whitelist_editable(project),
         {:ok, overview} <- client().memory_writers_overview(tenant_id, project.salix_group_id),
         {:ok, deny_external} <- resolve_deny_external(opts, overview),
         connects = MapSet.new(overview["connects"] || [], & &1["connect_id"]),
         lark_connects = lark_suite_connect_ids(overview["connects"] || []),
         {:ok, departments} <- resolve_departments(opts, overview, lark_connects),
         {:ok, keys} <- writer_keys(members, connects) do
      # A Swarm from before the whitelist has never had its leads written, and
      # changing department rules must recompile `department_principals`.
      if restricted or Keyword.has_key?(opts, :departments) or departments != [],
        do: sync_leads(project)

      payload =
        %{"restricted" => restricted, "members" => keys}
        |> then(&if(deny_external, do: Map.put(&1, "deny_external", true), else: &1))
        |> then(&if(departments == [], do: &1, else: Map.put(&1, "departments", departments)))

      client().update_group(project.salix_group_id, tenant_id, %{
        "inbound_whitelist" => payload
      })
    end
  end

  def set_inbound_whitelist(_org, _user_id, _project_id, _restricted, _members, _opts),
    do: {:error, :invalid_principal}

  defp resolve_deny_external(opts, overview) do
    case Keyword.fetch(opts, :deny_external) do
      :error ->
        {:ok, get_in(overview, ["inbound_whitelist", "deny_external"]) == true}

      {:ok, value} when is_boolean(value) ->
        {:ok, value}

      {:ok, _invalid} ->
        {:error, {:bad_request, "inbound_whitelist.deny_external must be a boolean"}}
    end
  end

  defp resolve_departments(opts, overview, lark_connects) do
    case Keyword.fetch(opts, :departments) do
      :error ->
        existing =
          case get_in(overview, ["inbound_whitelist", "departments"]) do
            list when is_list(list) -> Enum.filter(list, &is_map/1)
            _other -> []
          end

        {:ok, existing}

      {:ok, list} when is_list(list) ->
        department_rules(list, lark_connects)

      {:ok, _invalid} ->
        {:error, {:bad_request, "inbound_whitelist.departments must be a list"}}
    end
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
