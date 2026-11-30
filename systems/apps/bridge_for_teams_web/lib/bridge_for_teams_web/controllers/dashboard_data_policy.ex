defmodule BridgeForTeamsWeb.DashboardDataPolicy do
  @moduledoc """
  The Data policy page for `DashboardAPIController`: who may make one Agent
  Swarm's assistant change its memory, and its supervisors, who may have it
  search other Agent Swarms.

  `BridgeForTeams.MemoryWriters` resolves the Agent Swarm inside the org
  before any group id reaches Salix, so a forged id cannot write another
  organization's settings. The controller admits owners and admins only. A
  write answers with the settings read again, because the reader is looking at
  what they changed.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.MemoryWriters

  @doc "Who may change memory in one Agent Swarm, and its chat workspaces."
  def overview(org, project_id) do
    case MemoryWriters.overview(org, project_id) do
      {:ok, overview} ->
        {:ok,
         %{
           "memory_writers" => memory_writers(overview["memory_writers"]),
           "supervisors" => Enum.flat_map(overview["supervisors"] || [], &writer/1),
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
  def people(org, project_id, connect_id, %{"query" => query}) when is_binary(query) do
    case MemoryWriters.people(org, project_id, connect_id, query) do
      {:ok, people} -> {:ok, %{"people" => Enum.map(people, &public_person/1)}}
      {:error, reason} -> error(reason)
    end
  end

  def people(org, project_id, connect_id, %{"ids" => ids}) when is_binary(ids) do
    ids = ids |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    case MemoryWriters.describe_people(org, project_id, connect_id, ids) do
      {:ok, people} ->
        {:ok, %{"people" => Map.new(people, fn {id, p} -> {id, public_person(p)} end)}}

      {:error, reason} ->
        error(reason)
    end
  end

  def people(_org, _project_id, _connect_id, _params), do: error(:invalid_query)

  @doc "Set who may change memory, then read the settings again."
  def change(org, project_id, %{"memory_writers" => %{} = writers}) do
    case MemoryWriters.set(org, project_id, writers["restricted"], writers["writers"]) do
      {:ok, _result} -> overview(org, project_id)
      :ok -> overview(org, project_id)
      {:error, reason} -> error(reason)
    end
  end

  def change(org, project_id, %{"supervisors" => supervisors}) when is_list(supervisors) do
    case MemoryWriters.set_supervisors(org, project_id, supervisors) do
      {:ok, _result} -> overview(org, project_id)
      :ok -> overview(org, project_id)
      {:error, reason} -> error(reason)
    end
  end

  def change(_org, _project_id, _params), do: error(:invalid_principal)

  defp public_connect(connect), do: Map.take(connect, ~w(connect_id provider name))

  defp public_person(person), do: Map.take(person, ~w(id name email))

  defp writer(key) do
    case String.split(key, "|", parts: 3) do
      ["provider_user", connect_id, user_id] -> [%{"connect_id" => connect_id, "id" => user_id}]
      _other -> []
    end
  end

  defp memory_writers(%{"restricted" => restricted, "writers" => keys}) when is_list(keys),
    do: %{"restricted" => restricted == true, "writers" => Enum.flat_map(keys, &writer/1)}

  defp memory_writers(_absent), do: %{"restricted" => false, "writers" => []}

  defp error(:project_not_found),
    do:
      {:error, 404, "project_not_found", gettext("That Agent Swarm is no longer available."), %{}}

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
