defmodule BridgeForTeamsWeb.DashboardDataPolicy do
  @moduledoc """
  The Data policy page for `DashboardAPIController`: who may make one Agent
  Swarm's assistant change its memory, its supervisors, who may have it
  search other Agent Swarms, and its inbound whitelist, who may reach it
  through its Feishu and Lark connects (`SalixIM.LarkSuiteInboundGate`).
  A `"cxo"` Agent Swarm's whitelist is `locked`: it lists the Organization
  owners, the owner may read it, and a write is refused with 422
  `inbound_whitelist_locked`. A `"privacy"` Agent Swarm has no data policy and
  is not found.

  `BridgeForTeams.MemoryWriters` resolves the Agent Swarm inside the org
  before any group id reaches Salix, so a forged id cannot write another
  organization's settings, and checks the user is the Agent Swarm's admin, so
  an org admin gets not found for a `"cxo"` or `"privacy"` one. The
  controller admits owners and admins only. A
  write answers with the settings read again, because the reader is looking at
  what they changed.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.MemoryWriters

  @doc "Who may change memory in one Agent Swarm, and its chat workspaces."
  def overview(org, user, project_id) do
    case MemoryWriters.overview(org, user.id, project_id) do
      {:ok, overview} ->
        {:ok,
         %{
           "memory_writers" => memory_writers(overview["memory_writers"]),
           "supervisors" => Enum.flat_map(overview["supervisors"] || [], &writer/1),
           "inbound_whitelist" =>
             inbound_whitelist(overview["inbound_whitelist"], overview["project_kind"]),
           "lead_principals" => Enum.flat_map(overview["lead_principals"] || [], &writer/1),
           "department_principals_count" => length(overview["department_principals"] || []),
           "inbound_sync" => inbound_sync(overview["inbound_sync"]),
           "connects" => Enum.map(overview["connects"] || [], &public_connect/1)
         }}

      {:error, :project_not_found} ->
        error(:project_not_found)

      {:error, _reason} ->
        {:error, 503, "runtime_unavailable",
         gettext("These settings could not be read just now. Nothing has changed."), %{}}
    end
  end

  @doc """
  The people of one connect for the person picker: by `query` (name, email
  or id), or the names and emails of `ids` (comma-separated) the overview
  showed without one.
  """
  def people(org, user, project_id, connect_id, %{"query" => query}) when is_binary(query) do
    case MemoryWriters.people(org, user.id, project_id, connect_id, query) do
      {:ok, people} -> {:ok, %{"people" => Enum.map(people, &public_person/1)}}
      {:error, reason} -> error(reason)
    end
  end

  def people(org, user, project_id, connect_id, %{"ids" => ids}) when is_binary(ids) do
    ids = ids |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    case MemoryWriters.describe_people(org, user.id, project_id, connect_id, ids) do
      {:ok, people} ->
        {:ok, %{"people" => Map.new(people, fn {id, p} -> {id, public_person(p)} end)}}

      {:error, reason} ->
        error(reason)
    end
  end

  def people(_org, _user, _project_id, _connect_id, _params), do: error(:invalid_query)

  @doc "Departments of one Feishu or Lark connect for the inbound whitelist department picker."
  def departments(org, user, project_id, connect_id) do
    case MemoryWriters.departments(org, user.id, project_id, connect_id) do
      {:ok, %{"departments" => departments} = result} when is_list(departments) ->
        {:ok,
         %{
           "departments" => Enum.map(departments, &public_department/1),
           "complete" => result["complete"] == true
         }}

      {:error, reason} ->
        error(reason)
    end
  end

  @doc """
  The Swarm's recent refused or only observed Feishu and Lark events, newest
  first: metadata only, for an Organization owner or admin
  (`MemoryWriters.recent_blocks/3`). Nothing on the list lets anyone in.
  """
  def recent_blocks(org, user, project_id) do
    case MemoryWriters.recent_blocks(org, user.id, project_id) do
      {:ok, blocks} when is_list(blocks) ->
        {:ok, %{"blocks" => Enum.map(blocks, &public_block/1)}}

      {:error, :project_not_found} ->
        error(:project_not_found)

      {:error, _reason} ->
        error(:unavailable)
    end
  end

  @doc """
  The Swarm's whitelist requests still waiting for a lead, newest first, with
  their grade: for an Organization owner or admin
  (`MemoryWriters.pending_requests/3`). Leads decide them on the card.
  """
  def pending_requests(org, user, project_id) do
    case MemoryWriters.pending_requests(org, user.id, project_id) do
      {:ok, requests} when is_list(requests) ->
        {:ok, %{"requests" => Enum.map(requests, &public_request/1)}}

      {:error, :project_not_found} ->
        error(:project_not_found)

      {:error, _reason} ->
        error(:unavailable)
    end
  end

  @doc "Set who may change memory, then read the settings again."
  def change(org, user, project_id, %{"memory_writers" => %{} = writers}) do
    case MemoryWriters.set(org, user.id, project_id, writers["restricted"], writers["writers"]) do
      {:ok, _result} -> overview(org, user, project_id)
      :ok -> overview(org, user, project_id)
      {:error, reason} -> error(reason)
    end
  end

  def change(org, user, project_id, %{"supervisors" => supervisors})
      when is_list(supervisors) do
    case MemoryWriters.set_supervisors(org, user.id, project_id, supervisors) do
      {:ok, _result} -> overview(org, user, project_id)
      :ok -> overview(org, user, project_id)
      {:error, reason} -> error(reason)
    end
  end

  def change(org, user, project_id, %{"inbound_whitelist" => %{} = whitelist}) do
    actor_label = Map.get(user, :email) || Map.get(user, :name)

    case MemoryWriters.patch_inbound_whitelist(org, user.id, project_id, whitelist,
           actor_label: actor_label
         ) do
      {:ok, _result} -> overview(org, user, project_id)
      :ok -> overview(org, user, project_id)
      {:error, {:bad_request, _reason}} -> error(:inbound_whitelist_invalid)
      {:error, reason} -> error(reason)
    end
  end

  def change(_org, _user, _project_id, _params), do: error(:invalid_principal)

  defp public_connect(connect), do: Map.take(connect, ~w(connect_id provider name))

  @block_fields ~w(at first_at count provider connect_id external chat_type reason decision)

  # The person as the page names people (`id` of a connect), and no chat id:
  # the dashboard never answers raw provider chat ids
  # (`BridgeForTeamsWeb.ResponseSanitizer`).
  defp public_block(block),
    do: block |> Map.take(@block_fields) |> Map.put("id", block["open_id"] || "")

  defp public_request(request),
    do: Map.take(request, ~w(connect_id id via level reason department created_at))

  defp inbound_sync(%{} = sync) do
    %{
      "synced_at" => int(sync["synced_at"]),
      "unresolved" => int(sync["unresolved"]),
      "truncated" => sync["truncated"] == true,
      "departments" =>
        for %{} = dept <- List.wrap(sync["departments"]) do
          Map.take(dept, ~w(connect_id department_id count status reason))
        end
    }
  end

  defp inbound_sync(_absent), do: nil

  defp int(value) when is_integer(value), do: value
  defp int(_value), do: 0

  defp public_person(person), do: Map.take(person, ~w(id name email))

  defp public_department(dept), do: Map.take(dept, ~w(id name path parent_id))

  defp writer(key) do
    case String.split(key, "|", parts: 3) do
      ["provider_user", connect_id, user_id] -> [%{"connect_id" => connect_id, "id" => user_id}]
      _other -> []
    end
  end

  defp memory_writers(%{"restricted" => restricted, "writers" => keys}) when is_list(keys),
    do: %{"restricted" => restricted == true, "writers" => Enum.flat_map(keys, &writer/1)}

  defp memory_writers(_absent), do: %{"restricted" => false, "writers" => []}

  defp inbound_whitelist(whitelist, kind) do
    whitelist = if is_map(whitelist), do: whitelist, else: %{}

    %{
      "restricted" => kind == "cxo" or whitelist["restricted"] == true,
      "members" => Enum.flat_map(whitelist["members"] || [], &writer/1),
      "deny_external" => whitelist["deny_external"] == true,
      "departments" => public_departments(whitelist["departments"]),
      "locked" => kind == "cxo"
    }
  end

  defp public_departments(list) when is_list(list) do
    Enum.flat_map(list, fn
      %{
        "connect_id" => connect_id,
        "department_id" => department_id,
        "include_children" => include_children
      }
      when is_binary(connect_id) and is_binary(department_id) and is_boolean(include_children) ->
        [
          %{
            "connect_id" => connect_id,
            "department_id" => department_id,
            "include_children" => include_children
          }
        ]

      _other ->
        []
    end)
  end

  defp public_departments(_other), do: []

  defp error(:project_not_found),
    do:
      {:error, 404, "project_not_found", gettext("That Agent Swarm is no longer available."), %{}}

  defp error(:inbound_whitelist_locked),
    do:
      {:error, 422, "inbound_whitelist_locked",
       gettext(
         "This Agent Swarm's whitelist always holds the organization's owners and cannot be changed here."
       ), %{}}

  defp error(:inbound_whitelist_full),
    do:
      {:error, 422, "inbound_whitelist_full",
       gettext(
         "The inbound whitelist already holds 500 people. Remove someone before adding more."
       ), %{}}

  defp error(:inbound_whitelist_invalid),
    do:
      {:error, 422, "invalid_data_policy",
       gettext(
         "Choose up to 500 people or 50 departments from this Agent Swarm's Feishu or Lark connects."
       ), %{}}

  defp error({:missing_scope, scope}) when is_binary(scope),
    do:
      {:error, 422, "missing_scope",
       gettext(
         "This Feishu or Lark app lacks the %{scope} permission. Re-authorize the app in Swarm Connections or enable the scope and publish a new app version in the open platform.",
         scope: scope
       ), %{"scope" => scope}}

  defp error(:directory_read_failed),
    do:
      {:error, 503, "directory_unavailable",
       gettext(
         "Departments could not be read from Feishu or Lark right now. Check the app's Contacts permissions and data range in Swarm Connections, then try again."
       ), %{}}

  defp error(:connect_not_found),
    do:
      {:error, 404, "connect_not_found",
       gettext("That connect is no longer part of this organization."), %{}}

  defp error(:directory_incomplete),
    do:
      {:error, 503, "directory_incomplete",
       gettext(
         "The directory could not be read in full, so this person may still exist. Search by email, or check the app's contacts permission range."
       ), %{}}

  defp error({:connect_unavailable, _reason}), do: error(:unavailable)

  defp error(reason) when reason in [:unavailable, :timeout, :tenant_not_ready],
    do:
      {:error, 503, "runtime_unavailable",
       gettext("These settings could not be read just now. Nothing has changed."), %{}}

  defp error(reason) do
    case invalid_message(reason) do
      nil -> {:error, 500, "write_failed", gettext("That change could not be saved."), %{}}
      message -> {:error, 422, "invalid_data_policy", message, %{}}
    end
  end

  defp invalid_message(:invalid_principal), do: gettext("Choose a person from the list.")
  defp invalid_message(:invalid_query), do: gettext("Type a name, email or user id to search.")
  defp invalid_message({:bad_request, _reason}), do: gettext("A list holds at most 50 people.")
  defp invalid_message(_reason), do: nil
end
