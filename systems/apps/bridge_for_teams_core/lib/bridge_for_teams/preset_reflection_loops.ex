defmodule BridgeForTeams.PresetReflectionLoops do
  @moduledoc "Installs one persistent reflection Task and renders each eligible wake."
  require Logger
  alias BridgeForTeams.{Observability, ProactiveReflection}
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.{Organization, Project}

  @presets [
    {"2h", "Proactive reflection", %{"every_minutes" => 120}}
  ]

  @restore_audit_action "project_loop.preset_restored"

  @doc "Read-only catalog of built-in preset Loops."
  @spec presets() :: [%{key: String.t(), cadence: String.t(), name: String.t(), trigger: map()}]
  def presets do
    Enum.map(@presets, fn {cadence, name, trigger} ->
      %{key: cadence, cadence: cadence, name: name, trigger: trigger}
    end)
  end

  @doc "Look up one built-in preset by stable key."
  @spec fetch_preset(String.t()) :: {:ok, map()} | {:error, :not_found}
  def fetch_preset(key) when is_binary(key) do
    case Enum.find(presets(), &(&1.key == key)) do
      nil -> {:error, :not_found}
      preset -> {:ok, preset}
    end
  end

  def fetch_preset(_key), do: {:error, :not_found}

  @doc "Audit action name for restoring a built-in preset Loop."
  @spec restore_audit_action() :: String.t()
  def restore_audit_action, do: @restore_audit_action

  @doc """
  Built-in presets that currently have no live (non-ended) instance in `project`.

  Queries the Salix preset coordinator (`preset_reflection_status/2,3`) so that
  older Salix nodes without the coordinator fail closed (`[]`) even when the
  Swarm's Loops list is empty.
  """
  @spec missing_presets(Organization.t(), Project.t(), String.t(), keyword()) :: [map()]
  def missing_presets(org, project, loops_status, opts \\ [])

  def missing_presets(%Organization{} = org, %Project{} = project, "ok", opts) do
    if enabled?() and ProactiveReflection.eligible_project?(project, org) do
      catalog = presets()
      cadences = Enum.map(catalog, & &1.cadence)

      case fetch_preset_status(project.salix_group_id, cadences, opts) do
        {:ok, %{"supported" => true, "live_cadences" => live}} when is_list(live) ->
          live_set = MapSet.new(live)
          Enum.reject(catalog, &MapSet.member?(live_set, &1.cadence))

        _unsupported_or_error ->
          []
      end
    else
      []
    end
  end

  def missing_presets(_org, _project, _loops_status, _opts), do: []

  defp fetch_preset_status(group_id, cadences, opts) do
    case Keyword.get(opts, :timeout) do
      timeout when is_integer(timeout) and timeout > 0 ->
        case Client.call_optional(:preset_reflection_status, [
               group_id,
               cadences,
               [timeout: timeout]
             ]) do
          {:error, :unsupported} ->
            Client.call_optional(:preset_reflection_status, [group_id, cadences])

          other ->
            other
        end

      _ ->
        Client.call_optional(:preset_reflection_status, [group_id, cadences])
    end
  end

  def ensure_seeded(opts), do: ProactiveReflection.batch(opts, &seed/4)

  @doc """
  Restore one missing built-in preset Loop in `project` on behalf of a Swarm
  admin via the single-point Salix coordinator (`coordinate_preset_reflection_loop/1`).
  """
  @spec restore_preset(Organization.t(), Project.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def restore_preset(%Organization{} = org, %Project{} = project, preset_key, opts \\ []) do
    result =
      with {:ok, preset} <- fetch_preset(preset_key),
           :ok <- ensure_enabled(),
           :ok <- ensure_eligible(project, org),
           :ok <- ensure_billing(org),
           {:ok, router} <- fetch_router(project.salix_group_id),
           {:ok, %{"status" => "installed", "conversation_id" => conv_id} = reply} <-
             coordinate_preset(project.salix_group_id, router, preset, "restore") do
        {:ok, preset, conv_id, reply["client_request_id"]}
      end

    case result do
      {:ok, preset, conv_id, key} ->
        record_restore_audit(project, preset.key, conv_id, key, opts)
        {:ok, %{"status" => "ok", "preset_key" => preset.key, "conversation_id" => conv_id}}

      {:error, reason} ->
        record_restore_failure(project, preset_key, reason, opts)
        {:error, reason}
    end
  end

  defp ensure_enabled, do: if(enabled?(), do: :ok, else: {:error, :preset_disabled})

  defp ensure_eligible(project, org) do
    if ProactiveReflection.eligible_project?(project, org),
      do: :ok,
      else: {:error, :ineligible_project}
  end

  defp ensure_billing(org) do
    case ProactiveReflection.check_billing(org) do
      :ok -> :ok
      {:skip, :billing_unavailable} -> {:error, :billing_unavailable}
      {:skip, reason} -> {:error, {:billing_blocked, reason}}
    end
  end

  defp fetch_router(group) do
    case ProactiveReflection.fetch_router_agent_id(group) do
      {:ok, router} -> {:ok, router}
      {:skip, reason} -> {:error, {:router_unavailable, reason}}
    end
  end

  defp coordinate_preset(group, router, preset, mode) do
    Client.call_optional(:coordinate_preset_reflection_loop, [
      %{
        "group_id" => group,
        "router_id" => router,
        "cadence" => preset.cadence,
        "name" => preset.name,
        "trigger" => preset.trigger,
        "mode" => mode
      }
    ])
  end

  defp record_restore_audit(project, preset_key, conv_id, key, opts) do
    case Observability.record_audit(%{
           org_id: project.org_id,
           actor_user_id: Keyword.get(opts, :actor_user_id),
           actor_label: Keyword.get(opts, :actor_label),
           action: @restore_audit_action,
           resource_type: "project_loop",
           resource_id: preset_key,
           resource_label: project.name,
           result: "ok",
           request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
           metadata: %{
             "project_id" => project.id,
             "salix_group_id" => project.salix_group_id,
             "preset_key" => preset_key,
             "conversation_id" => conv_id,
             "client_request_id" => key,
             "surface" => "loop"
           }
         }) do
      {:ok, _audit} ->
        :ok

      {:error, reason} ->
        Logger.warning("preset_loop_restore_audit_failed reason=#{inspect(reason)}")
    end
  end

  defp record_restore_failure(project, preset_key, reason, opts) do
    case Observability.record_write_attempt(%{
           org_id: project.org_id,
           actor_user_id: Keyword.get(opts, :actor_user_id),
           actor_label: Keyword.get(opts, :actor_label),
           action: @restore_audit_action,
           resource_type: "project_loop",
           resource_id: if(is_binary(preset_key), do: preset_key, else: nil),
           resource_label: project.name,
           result: "failed",
           reason: restore_reason_class(reason),
           request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
           surface: "loop",
           metadata: %{
             "project_id" => project.id,
             "salix_group_id" => project.salix_group_id,
             "preset_key" => if(is_binary(preset_key), do: preset_key, else: nil),
             "surface" => "loop"
           }
         }) do
      {:ok, _audit} ->
        :ok

      {:error, audit_reason} ->
        Logger.warning(
          "preset_loop_restore_write_attempt_audit_failed reason=#{inspect(audit_reason)}"
        )
    end
  end

  defp restore_reason_class({tag, _detail}) when is_atom(tag), do: tag
  defp restore_reason_class({tag, _scope, _max}) when is_atom(tag), do: tag
  defp restore_reason_class(reason) when is_atom(reason), do: reason
  defp restore_reason_class(_reason), do: :write_failed

  defp seed(project, org, _, _) do
    group = project.salix_group_id

    with :ok <- ProactiveReflection.check_billing(org),
         {:ok, router} <- ProactiveReflection.fetch_router_agent_id(group) do
      for preset <- presets() do
        case coordinate_preset(group, router, preset, "seed") do
          {:ok, %{"status" => "installed", "client_request_id" => key}} ->
            {:started, preset.cadence, key}

          {:ok, %{"status" => "skipped", "reason" => "already_exists"}} ->
            {:skip, :already_exists}

          {:ok, %{"status" => "skipped", "reason" => "in_progress"}} ->
            {:skip, :in_progress}

          {:ok, %{"status" => "skipped", "reason" => "already_attempted"}} ->
            {:skip, :already_attempted}

          {:ok, %{"status" => "skipped"}} ->
            {:skip, :skipped}

          {:error, reason} ->
            Logger.warning(
              "preset reflection seed deferred cadence=#{preset.cadence} reason=#{inspect(reason, limit: 4, printable_limit: 80)}"
            )

            {:error, preset.cadence, reason}
        end
      end
    else
      {:skip, reason} -> [{:skipped, reason}]
    end
  end

  def enabled?, do: ProactiveReflection.Worker.enabled?()

  def wake(group, cadence, wake_ctx \\ %{}) do
    if enabled?(),
      do: ProactiveReflection.preset_prompt(group, cadence, SystemsClock.utc_now(), wake_ctx),
      else: {:skip, :disabled}
  end
end
