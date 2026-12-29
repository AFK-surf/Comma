defmodule BridgeForTeams.Loops do
  @moduledoc """
  The Background Loops of a project's Agent Swarm, for its admin dashboard.

  Salix is the source of truth: a Loop is a row that `SalixAgent.Loops` owns
  (docs/salix/tasks-background-execution.md, "Background loops"). Listing is
  owner-filtered in Salix: this context asks over `:erpc` for exactly the
  project's Salix agent ids plus its Salix group, so another Swarm's Loops
  are neither queried nor transferred. Each Loop is decorated with its
  owning agent when that agent is one of the project's.

  Pause, resume and end act only on a Loop that this listing returns, and
  go through the domain rules of `SalixAgent.Loops`: a Loop that is
  pending or ended cannot pause, an active Loop cannot resume, and resume
  respects the active Loop quota. End is `ended` with reason `cancelled`;
  a Loop Task is cancelled with its Loop. Every write is audited.
  """
  require Logger

  alias BridgeForTeams.{Agents, Observability}
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.{Agent, Project}

  @actions %{pause: :pause_loop, resume: :resume_loop, end: :end_loop}

  @doc """
  The project's Loops, live newest first then ended.

  Each Loop is the Salix owner view (`loop_id`, `agent_id`, `name`, `kind`,
  `task_conversation_id`, `trigger`, `product_event`, `status`,
  `paused_by`, `run_count`, `max_runs`, `ends_at`, `next_run_at`,
  `last_run_at`, `ended_at`, `ended_reason`, `created_at`, `created_by`),
  plus `bft_agent_id` and `agent_name` when its agent is one of the
  project's. Answers `{:error, reason}` when Salix cannot be read.
  """
  @spec list_project_loops(Project.t()) :: {:ok, [map()]} | {:error, term()}
  def list_project_loops(%Project{} = project) do
    with {:ok, agents} <- Agents.fetch_agents(project.id) do
      agents_by_salix_id = Map.new(agents, &{&1.salix_agent_id, &1})

      with {:ok, loops} when is_list(loops) <-
             Client.impl().list_loops_for_owners(
               Map.keys(agents_by_salix_id),
               project.salix_group_id
             ) do
        {:ok,
         loops
         |> Enum.filter(&owned?(&1, agents_by_salix_id, project.salix_group_id))
         |> Enum.map(&decorate(&1, agents_by_salix_id))}
      end
    end
  end

  # Salix filters by owner already; this keeps a row of another Swarm out
  # even if a Salix node answers more than it was asked.
  defp owned?(%{"agent_id" => agent_id} = loop, agents_by_salix_id, group_id) do
    Map.has_key?(agents_by_salix_id, agent_id) or
      (is_binary(group_id) and loop["group_id"] == group_id)
  end

  defp owned?(_loop, _agents_by_salix_id, _group_id), do: false

  defp decorate(loop, agents_by_salix_id) do
    case agents_by_salix_id[loop["agent_id"]] do
      %Agent{} = agent ->
        Map.merge(loop, %{
          "bft_agent_id" => agent.id,
          "agent_name" => agent.salix["name"] || agent.salix_agent_id
        })

      nil ->
        loop
    end
  end

  @doc """
  Pause, resume or end (`action`) the Loop `loop_id` of the project.

  Answers `:ok`, `{:error, :not_found}` when the project has no such Loop,
  the Salix domain refusal (`{:not_active, status}`, `:already_active`,
  `:agent_archived`, `{:quota, scope, max}`), or the Salix read error. A
  success is audited as `project_loop.<action>d`; a failure as a write
  attempt.
  """
  @spec manage_project_loop(Project.t(), String.t(), :pause | :resume | :end, keyword()) ::
          :ok | {:error, term()}
  def manage_project_loop(%Project{} = project, loop_id, action, opts \\ [])
      when is_binary(loop_id) and is_map_key(@actions, action) do
    audit_action = audit_action(action)

    result =
      with {:ok, loop} <- find_project_loop(project, loop_id) do
        case apply(Client.impl(), @actions[action], [loop["agent_id"], loop_id]) do
          {:ok, _view} -> {:ok, loop}
          {:error, reason} -> {:error, reason, loop}
        end
      end

    case result do
      {:ok, loop} ->
        record_audit(project, audit_action, loop_id, loop, opts)
        :ok

      {:error, reason, loop} ->
        record_write_attempt(project, audit_action, loop_id, loop, reason, opts)
        {:error, reason}

      {:error, reason} ->
        record_write_attempt(project, audit_action, loop_id, nil, reason, opts)
        {:error, reason}
    end
  end

  @doc """
  Update the timed trigger of the Loop `loop_id` of the project.
  """
  @spec update_project_loop_trigger(Project.t(), String.t(), map(), keyword()) ::
          :ok | {:error, term()}
  def update_project_loop_trigger(%Project{} = project, loop_id, trigger_attrs, opts \\ [])
      when is_binary(loop_id) and is_map(trigger_attrs) do
    audit_action = audit_action(:update_trigger)

    result =
      with {:ok, loop} <- find_project_loop(project, loop_id) do
        case Client.call_optional(:update_loop_trigger, [
               loop["agent_id"],
               loop_id,
               trigger_attrs
             ]) do
          {:ok, view} -> {:ok, loop, view}
          {:error, reason} -> {:error, reason, loop}
        end
      end

    case result do
      {:ok, loop, view} ->
        extra = %{
          "previous_trigger" => Map.get(view, "previous_trigger", loop["trigger"]),
          "trigger" => Map.get(view, "trigger", trigger_attrs)
        }

        record_audit(project, audit_action, loop_id, loop, opts, extra)
        :ok

      {:error, reason, loop} ->
        record_write_attempt(project, audit_action, loop_id, loop, reason, opts)
        {:error, reason}

      {:error, reason} ->
        record_write_attempt(project, audit_action, loop_id, nil, reason, opts)
        {:error, reason}
    end
  end

  @doc "The audit action of a Loop write."
  @spec audit_action(:pause | :resume | :end | :update_trigger) :: String.t()
  def audit_action(:pause), do: "project_loop.paused"
  def audit_action(:resume), do: "project_loop.resumed"
  def audit_action(:end), do: "project_loop.ended"
  def audit_action(:update_trigger), do: "project_loop.trigger_updated"

  defp find_project_loop(project, loop_id) do
    with {:ok, loops} <- list_project_loops(project) do
      case Enum.find(loops, &(&1["loop_id"] == loop_id)) do
        nil -> {:error, :not_found}
        loop -> {:ok, loop}
      end
    end
  end

  defp record_audit(project, action, loop_id, loop, opts, extra_metadata \\ %{}) do
    case Observability.record_audit(%{
           org_id: project.org_id,
           actor_user_id: Keyword.get(opts, :actor_user_id),
           actor_label: Keyword.get(opts, :actor_label),
           action: action,
           resource_type: "project_loop",
           resource_id: loop_id,
           resource_label: label(loop_id, loop),
           result: "ok",
           request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
           metadata: Map.merge(metadata(project, loop_id, loop), extra_metadata)
         }) do
      {:ok, _audit} ->
        :ok

      {:error, reason} ->
        Logger.warning("loop_audit_failed action=#{action} reason=#{inspect(reason)}")
    end
  end

  defp record_write_attempt(project, action, loop_id, loop, reason, opts) do
    case Observability.record_write_attempt(%{
           org_id: project.org_id,
           actor_user_id: Keyword.get(opts, :actor_user_id),
           actor_label: Keyword.get(opts, :actor_label),
           action: action,
           resource_type: "project_loop",
           resource_id: loop_id,
           resource_label: label(loop_id, loop),
           result: "failed",
           reason: reason_class(reason),
           request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
           surface: "loop",
           metadata: metadata(project, loop_id, loop)
         }) do
      {:ok, _audit} ->
        :ok

      {:error, audit_reason} ->
        Logger.warning(
          "loop_write_attempt_audit_failed action=#{action} reason=#{inspect(audit_reason)}"
        )
    end
  end

  # Only the refusal's tag: a domain error may carry identifiers.
  defp reason_class({tag, _detail}) when is_atom(tag), do: tag
  defp reason_class({tag, _scope, _max}) when is_atom(tag), do: tag
  defp reason_class(reason) when is_atom(reason), do: reason
  defp reason_class(_reason), do: :unexpected

  defp label(_loop_id, %{"name" => name}) when is_binary(name) and name != "", do: name
  defp label(loop_id, _loop), do: loop_id

  defp metadata(project, loop_id, loop) do
    %{
      "project_id" => project.id,
      "salix_group_id" => project.salix_group_id,
      "loop_id" => loop_id,
      "salix_agent_id" => loop && loop["agent_id"],
      "bft_agent_id" => loop && loop["bft_agent_id"],
      "task_conversation_id" => loop && loop["task_conversation_id"],
      "kind" => loop && loop["kind"]
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end
end
