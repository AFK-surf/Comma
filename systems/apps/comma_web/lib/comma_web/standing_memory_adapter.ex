defmodule CommaWeb.StandingMemoryAdapter do
  @moduledoc """
  `SalixAgent.StandingMemoryPort` implementation wired by `CommaWeb.Application`.

  Determines sole-owner Standing Memory eligibility for `(tenant_id, group_id)`:
    * Personal Workspace & active 1:1 Team Workspace with a sole owner and
      non-privacy Group: `eligible?: true`, enabled by default (D2=A), honoring
      both workspace-level and organization-level kill switches.
    * Multi-owner CFT Swarms, `privacy` Groups, suspended/unbound/deleted Team
      Workspaces, or any lookup error: `eligible?: false` (fail-closed).
    * Implements `eligibility_with_memory/3` so `StandingMemoryContext` reads
      the `condensed_workspaces` row at most once per turn.
  """

  @behaviour SalixAgent.StandingMemoryPort

  alias Comma.Data.Workspace
  alias Comma.{Repo, StandingMemory, Workspaces}
  alias Salix.Control.Groups
  alias SalixAgent.StandingMemoryPort
  alias SalixStore.CondensedWorkspaces

  @impl true
  def eligibility(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    case resolve_workspace(tenant_id, group_id) do
      {:ok, :privacy} ->
        {:ok, StandingMemoryPort.ineligible(privacy_group?: true)}

      {:ok, owner_user_id, workspace} ->
        case StandingMemory.effective_toggle_checked(workspace) do
          {:ok, {enabled?, org_disabled?}} ->
            {:ok,
             %{
               eligible?: true,
               sole_owner_user_id: owner_user_id,
               privacy_group?: false,
               enabled?: enabled?,
               org_disabled?: org_disabled?,
               binding_version: StandingMemory.effective_binding_version(workspace),
               workspace_kind: workspace.kind
             }}

          {:error, :standing_memory_unavailable} ->
            {:error, :standing_memory_unavailable}
        end

      :ineligible ->
        {:ok, StandingMemoryPort.ineligible()}

      {:error, :standing_memory_unavailable} ->
        {:error, :standing_memory_unavailable}
    end
  rescue
    _ -> {:error, :standing_memory_unavailable}
  catch
    :exit, _ -> {:error, :standing_memory_unavailable}
  end

  def eligibility(_tenant_id, _group_id), do: {:ok, StandingMemoryPort.ineligible()}

  @impl true
  def eligibility_with_memory(tenant_id, group_id, agent_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_binary(agent_id) and agent_id != "" do
    case resolve_workspace(tenant_id, group_id) do
      {:ok, :privacy} ->
        {:ok, StandingMemoryPort.ineligible(privacy_group?: true), nil}

      {:ok, owner_user_id, workspace} ->
        with {:ok, memory} <- CondensedWorkspaces.get_standing_memory(group_id, agent_id),
             ws_enabled? = Map.get(memory, :workspace_enabled?, true),
             {:ok, {enabled?, org_disabled?}} <-
               StandingMemory.effective_toggle_checked(workspace, ws_enabled?) do
          {:ok,
           %{
             eligible?: true,
             sole_owner_user_id: owner_user_id,
             privacy_group?: false,
             enabled?: enabled?,
             org_disabled?: org_disabled?,
             binding_version: StandingMemory.effective_binding_version(workspace),
             workspace_kind: workspace.kind
           }, memory}
        else
          {:error, _reason} ->
            {:error, :standing_memory_unavailable}
        end

      :ineligible ->
        {:ok, StandingMemoryPort.ineligible(), nil}

      {:error, :standing_memory_unavailable} ->
        {:error, :standing_memory_unavailable}
    end
  rescue
    _ -> {:error, :standing_memory_unavailable}
  catch
    :exit, _ -> {:error, :standing_memory_unavailable}
  end

  def eligibility_with_memory(_tenant_id, _group_id, _agent_id),
    do: {:ok, StandingMemoryPort.ineligible(), nil}

  @impl true
  def personal_provider_user_owner?(group_id, connect_id, subject_id, owner_user_id) do
    CommaWeb.PersonalIMSendAdapter.personal_provider_user_owner?(
      group_id,
      connect_id,
      subject_id,
      owner_user_id
    )
  end

  defp resolve_workspace(tenant_id, group_id) do
    case Groups.get(group_id) do
      {:ok, %{"project_kind" => "privacy"}} ->
        {:ok, :privacy}

      {:error, reason} when reason not in [:not_found, :invalid_group_id] ->
        {:error, :standing_memory_unavailable}

      _ ->
        with {:ok, owner_user_id} <- Workspaces.sole_owner_user_id(group_id),
             %Workspace{
               salix_tenant_id: ^tenant_id,
               status: "active",
               kind: kind
             } = workspace
             when kind in ["standard", "team"] <-
               Repo.get_by(Workspace, salix_group_id: group_id) do
          {:ok, owner_user_id, workspace}
        else
          _ -> :ineligible
        end
    end
  end
end
