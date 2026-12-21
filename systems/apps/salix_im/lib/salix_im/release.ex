defmodule SalixIM.Release do
  @moduledoc """
  Release-native maintenance entrypoints for `bin/comma eval` — the
  production runtime image ships the OTP release only (no Mix). Legacy
  conversation cutovers start `:salix_store` and, where needed, a local
  Registry + owner fleet with recovery wake disabled; they never start the
  `:salix_im` application, provider runtime, recovery scanner, or web.

      bin/comma eval 'SalixIM.Release.migrate_conversation_participant_states(confirm_no_writers: true)'
      bin/comma eval 'SalixIM.Release.migrate_task_statuses(confirm_no_writers: true)'
      bin/comma eval 'SalixIM.Release.migrate_participant_notification_filters(confirm_no_writers: true)'

  `eval` runs the release config providers (runtime.exs → config.json)
  before this code, so the S3 backend is fully configured. Failures
  raise, which `bin/comma eval` surfaces as a nonzero exit for the
  runbook's gate steps.
  """

  alias SalixIM.Migrations.{
    ConversationParticipantNotificationFilter,
    ConversationParticipantStatesFlat,
    TaskConversationStatus
  }

  alias SalixIM.ProviderConnects

  @doc """
  Exclusively migrate legacy participant notification-filter fields.

  Existing filters are preserved unchanged. Legacy booleans map to
  `messages: all|none` and `statuses: none`, then the legacy field is removed.
  The command is safe to rerun and must finish before the candidate serving
  runtime starts.
  """
  def migrate_participant_notification_filters(opts \\ []) do
    require_no_writers!(opts, "participant notification-filter cutover")
    ensure_started = Keyword.get(opts, :ensure_started, &Application.ensure_all_started/1)
    {:ok, _} = ensure_started.(:salix_store)
    :ok = ensure_release_conversation_owners()

    case ConversationParticipantNotificationFilter.run(limit: opts[:limit]) do
      {:ok, stats} ->
        stats

      {:error, reason} ->
        raise "participant notification-filter cutover failed: #{inspect(reason)}"
    end
  end

  @doc """
  Exclusively cut over legacy nested conversation participant state.

  The runtime reads only the flat projection, so this must finish while every IM
  writer is quiesced and before the new runtime starts. It is safe to rerun.
  """
  def migrate_conversation_participant_states(opts \\ []) do
    require_no_writers!(opts, "participant-state cutover")

    ensure_started = Keyword.get(opts, :ensure_started, &Application.ensure_all_started/1)
    {:ok, _} = ensure_started.(:salix_store)

    case ConversationParticipantStatesFlat.run(limit: opts[:limit]) do
      {:ok, stats} ->
        IO.puts(
          "participant-state cutover complete: #{stats.migrated} migrated, " <>
            "#{stats.skipped} skipped across #{stats.pages} page(s)"
        )

        stats

      {:error, {:participant_state_migration_failed, stats}} ->
        raise "participant-state cutover failed: #{inspect(stats)}"
    end
  end

  @doc """
  Materialize the legacy non-Workflow Task display status as Conversation status.

  The migration preserves all Task completion and command facts, skips recurring
  Tasks and is safe to rerun. It must finish before the runtime drops the legacy
  display projection.
  """
  def migrate_task_statuses(opts \\ []) do
    require_no_writers!(opts, "Task Conversation status cutover")
    ensure_started = Keyword.get(opts, :ensure_started, &Application.ensure_all_started/1)
    {:ok, _} = ensure_started.(:salix_store)
    :ok = ensure_release_conversation_owners()

    case TaskConversationStatus.run(limit: opts[:limit]) do
      {:ok, stats} -> stats
      {:error, reason} -> raise "Task Conversation status cutover failed: #{inspect(reason)}"
    end
  end

  def retire_task_graphs(opts \\ []) do
    require_no_writers!(opts, "Task graph retirement")
    ensure_started = Keyword.get(opts, :ensure_started, &Application.ensure_all_started/1)
    {:ok, _} = ensure_started.(:salix_store)
    :ok = ensure_release_conversation_owners()
    run_migration!(SalixIM.Migrations.TaskGraphRetirement, "Task graph retirement")
  end

  @doc """
  Replace the legacy display name of one Feishu or Lark connect (#5912)
  through `SalixIM.ProviderConnects.replace_legacy_app_name/5`, which writes
  `app_name` and `updated_at` only, in one CAS that still requires the
  `:expected` name (default `"Bridge"`). A dry run unless `apply: true`. Any
  refusal raises, so a runbook step exits nonzero. It needs no writer quiesce.

      bin/comma eval 'SalixIM.Release.replace_legacy_app_name(tenant_id, group_id, connect_id, name)'
      bin/comma eval 'SalixIM.Release.replace_legacy_app_name(tenant_id, group_id, connect_id, name, apply: true)'
  """
  def replace_legacy_app_name(tenant_id, group_id, connect_id, app_name, opts \\ []) do
    ensure_started = Keyword.get(opts, :ensure_started, &Application.ensure_all_started/1)
    {:ok, _} = ensure_started.(:salix_store)

    case ProviderConnects.replace_legacy_app_name(
           tenant_id,
           group_id,
           connect_id,
           app_name,
           dry_run: Keyword.get(opts, :apply, false) != true,
           expected: Keyword.get(opts, :expected, "Bridge")
         ) do
      {:ok, result} -> result
      {:error, reason} -> raise "legacy app_name replacement refused: #{inspect(reason)}"
    end
  end

  defp require_no_writers!(opts, operation) do
    unless Keyword.get(opts, :confirm_no_writers, false) do
      raise "refusing #{operation} without confirm_no_writers: true"
    end
  end

  defp run_migration!(module, operation) do
    case module.run() do
      {:ok, stats} -> stats
      {:error, reason} -> raise "#{operation} failed: #{inspect(reason)}"
    end
  end

  defp ensure_release_conversation_owners do
    registry = SystemsRuntime.Proc.whereis(SalixIM.ConversationRegistry)
    fleet = SystemsRuntime.Proc.whereis(SalixIM.ConversationFleetSup)

    cond do
      registry != nil and fleet != nil ->
        :ok

      registry == nil and fleet == nil ->
        SystemsRuntime.put_env(
          :salix_im,
          :conversation_placement,
          SalixIM.ConversationPlacement.LocalFleet
        )

        children = [
          {SystemsRuntime.Registry,
           keys: :unique,
           name: SalixIM.ConversationRegistry,
           partitions: System.schedulers_online()},
          {SystemsRuntime.DynamicSupervisor,
           name: SalixIM.ConversationFleetSup, strategy: :one_for_one}
        ]

        case SystemsRuntime.Supervisor.start_link(children,
               strategy: :rest_for_one,
               name: SalixIM.ReleaseConversationOwnerSupervisor
             ) do
          {:ok, _pid} ->
            :ok

          {:error, reason} ->
            raise "failed to start release conversation owners: #{inspect(reason)}"
        end

      true ->
        raise "refusing cutover with a partially running conversation owner supervisor"
    end
  end
end
