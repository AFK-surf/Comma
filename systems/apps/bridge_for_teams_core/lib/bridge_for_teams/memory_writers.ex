defmodule BridgeForTeams.MemoryWriters do
  @moduledoc """
  Org-scoped product boundary over who may make an Agent Swarm's assistant
  change its memory (`memory_writers` on the Salix Group record).

  `SalixIM.MemoryWriters` reads the setting; this module owns the two things
  Salix cannot know: **which org a group belongs to**, and **who may change
  it**. Every call starts from an org and a project and resolves the project's
  Salix group inside that org before it reaches Salix, so a forged group id in
  a form post cannot become a cross-organization write. The write goes through
  the group control API (`Salix.Control.Groups`), which validates it.
  """

  alias BridgeForTeams.Schema.Organization
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.{Orgs, Projects}

  @type result :: {:ok, term()} | {:error, term()}

  @doc "Who may change memory in one project, and its chat connects."
  @spec overview(Organization.t() | String.t(), String.t()) :: result()
  def overview(org, project_id) do
    with {:ok, tenant_id, group_id} <- scope(org, project_id),
         do: client().memory_writers_overview(tenant_id, group_id)
  end

  @doc """
  Says who may make the assistant change its memory. While `restricted` is
  false anyone may; while it is true only the people in `writers`. Each entry
  names one of this Group's connects and a provider user id in it. The list is
  kept when the switch is off.
  """
  @spec set(Organization.t() | String.t(), String.t(), term(), term()) :: result()
  def set(org, project_id, restricted, writers)
      when is_boolean(restricted) and is_list(writers) do
    with {:ok, tenant_id, group_id} <- scope(org, project_id),
         {:ok, overview} <- client().memory_writers_overview(tenant_id, group_id),
         connects = MapSet.new(overview["connects"] || [], & &1["connect_id"]),
         {:ok, keys} <- writer_keys(writers, connects) do
      client().update_group(group_id, tenant_id, %{
        "memory_writers" => %{"restricted" => restricted, "writers" => keys}
      })
    end
  end

  def set(_org, _project_id, _restricted, _writers), do: {:error, :invalid_principal}

  @doc """
  Names the Group's supervisors: the provider users who may have its agents
  search other Agent Swarms. The list replaces the stored one. Each entry
  names one of this Group's connects and a provider user id in it.
  """
  @spec set_supervisors(Organization.t() | String.t(), String.t(), term()) :: result()
  def set_supervisors(org, project_id, supervisors) when is_list(supervisors) do
    with {:ok, tenant_id, group_id} <- scope(org, project_id),
         {:ok, overview} <- client().memory_writers_overview(tenant_id, group_id),
         connects = MapSet.new(overview["connects"] || [], & &1["connect_id"]),
         {:ok, keys} <- writer_keys(supervisors, connects) do
      # The Group record keeps the setting under its historical key.
      client().update_group(group_id, tenant_id, %{"ifc" => %{"supervisors" => keys}})
    end
  end

  def set_supervisors(_org, _project_id, _supervisors), do: {:error, :invalid_principal}

  @doc "People of one connect whose name, email or id matches `query`."
  def people(org, project_id, connect_id, query) do
    with {:ok, tenant_id, group_id} <- scope(org, project_id),
         {:ok, connect_id} <- present(connect_id, :connect_not_found),
         {:ok, query} <- present(query, :invalid_query) do
      client().data_policy_people(tenant_id, group_id, connect_id, query)
    end
  end

  @doc "Names and emails of up to 50 ids of one connect."
  def describe_people(org, project_id, connect_id, ids) when is_list(ids) do
    with {:ok, tenant_id, group_id} <- scope(org, project_id),
         {:ok, connect_id} <- present(connect_id, :connect_not_found) do
      client().data_policy_describe_people(tenant_id, group_id, connect_id, Enum.take(ids, 50))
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

  # A project id the caller supplied becomes a group id only if this org owns
  # that project.
  defp scope(org, project_id) do
    with {:ok, %Organization{} = org} <- fetch_org(org),
         {:ok, tenant_id} <- tenant_id(org),
         {:ok, project} <- project(org, project_id) do
      {:ok, tenant_id, project.salix_group_id}
    end
  end

  defp project(org, project_id) do
    with {:ok, _uuid} <- Ecto.UUID.cast(project_id),
         {:ok, project} <- Projects.get_project(project_id),
         true <- project.org_id == org.id and is_nil(project.archived_at),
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
