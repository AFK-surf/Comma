defmodule SalixIM.Release do
  @moduledoc """
  Release-native maintenance entrypoints for `bin/comma eval` — the
  production runtime image ships the OTP release only (no Mix), and the
  identity-audit maintenance window asserts "no writers". Audit and flat-state
  cutover start only `:salix_store`. Legacy conversation cutover additionally
  starts a local Registry + owner fleet with recovery wake disabled; it never
  starts the `:salix_im` application, provider runtime, recovery scanner, or web.

      bin/comma eval 'SalixIM.Release.identity_audit()'
      bin/comma eval 'SalixIM.Release.identity_audit(fix: true, confirm_no_writers: true)'
      bin/comma eval 'SalixIM.Release.identity_audit(assert_clean: true)'
      bin/comma eval 'SalixIM.Release.migrate_conversation_storage(confirm_no_writers: true)'
      bin/comma eval 'SalixIM.Release.migrate_conversation_participant_states(confirm_no_writers: true)'
      bin/comma eval 'SalixIM.Release.migrate_conversation_pins(confirm_no_writers: true)'
      bin/comma eval 'SalixIM.Release.migrate_task_statuses(confirm_no_writers: true)'
      bin/comma eval 'SalixIM.Release.migrate_participant_notification_filters(confirm_no_writers: true)'
      bin/comma rpc 'IO.inspect(SalixIM.Release.slack_group_triage("<tenant_id>", :status), limit: :infinity)'

  `eval` runs the release config providers (runtime.exs → config.json)
  before this code, so the S3 backend is fully configured. Failures
  raise, which `bin/comma eval` surfaces as a nonzero exit for the
  runbook's gate steps — `assert_clean: true` makes a read-only audit
  itself a GATE: any deprecated key (or unsettled duplicate group)
  raises, so "re-audit clean" is an enforced exit status, not prose.
  Run `slack_group_triage/3` on a running Salix serving node via
  `bin/comma rpc` with explicit `IO.inspect(..., limit: :infinity)` so
  the returned map prints and no cold-start node env or extra sweepers
  are started.
  """

  alias SalixIM.Migrations.{
    ConversationDeliveryParticipantFields,
    ConversationParticipantNotificationFilter,
    ConversationParticipantStatesFlat,
    ConversationPinsAggregate,
    ConversationStorageSegmented,
    TaskConversationStatus
  }

  alias SalixIM.{ProviderConnects, ProviderIdentityAudit}

  @doc """
  Cut over flat conversations and normalize their delivery records.

  Canonical writes run through a quiesced local owner fleet, not migration-owned
  storage code. Run the flat participant-state cutover afterward.
  """
  def migrate_conversation_storage(opts \\ []) do
    require_no_writers!(opts, "conversation storage cutover")
    ensure_started = Keyword.get(opts, :ensure_started, &Application.ensure_all_started/1)
    {:ok, _} = ensure_started.(:salix_store)
    :ok = ensure_release_conversation_owners()

    segmented = run_migration!(ConversationStorageSegmented, "conversation storage cutover")

    deliveries =
      run_migration!(
        ConversationDeliveryParticipantFields,
        "conversation delivery field cutover"
      )

    %{segmented: segmented, deliveries: deliveries}
  end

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
  Exclusively cut over legacy per-pin objects to one bounded aggregate per group.

  The runtime has no legacy read fallback. This command must complete while
  every IM writer is quiesced and before the new runtime starts.
  """
  def migrate_conversation_pins(opts \\ []) do
    require_no_writers!(opts, "conversation-pin aggregate cutover")
    ensure_started = Keyword.get(opts, :ensure_started, &Application.ensure_all_started/1)
    {:ok, _} = ensure_started.(:salix_store)
    :ok = ensure_release_conversation_owners()

    run_migration!(ConversationPinsAggregate, "conversation-pin aggregate cutover")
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

  @doc """
  Moves one tenant on or off Slack group triage (`SalixIM.GroupTriage.Slack`;
  no tenant is on by default), or shows where it is. `<tenant_id>` is the
  organization's `salix_tenant_id` (`""` and `"*"` are refused on both preview
  and apply). `:enable` and `:disable` are dry runs unless `apply: true`; a
  dry run writes no triage state. Any refusal or failed read raises, so a
  runbook step exits nonzero. It needs no writer quiesce: every node reads
  the rollout on each use.

  Run on a running Salix serving node via `bin/comma rpc` with explicit
  `IO.inspect(..., limit: :infinity)` (cold-start `bin/comma eval` lacks
  `SALIX_SNOWFLAKE_WORKER_ID`, starts extra `:salix_store` sweepers, and
  prints nothing for the returned map):

      bin/comma rpc 'IO.inspect(SalixIM.Release.slack_group_triage("<tenant_id>", :status), limit: :infinity)'
      bin/comma rpc 'IO.inspect(SalixIM.Release.slack_group_triage("<tenant_id>", :enable), limit: :infinity)'
      bin/comma rpc 'IO.inspect(SalixIM.Release.slack_group_triage("<tenant_id>", :enable, apply: true, updated_by: "<who>"), limit: :infinity)'
      bin/comma rpc 'IO.inspect(SalixIM.Release.slack_group_triage("<tenant_id>", :disable), limit: :infinity)'
      bin/comma rpc 'IO.inspect(SalixIM.Release.slack_group_triage("<tenant_id>", :disable, apply: true), limit: :infinity)'

  Move a tenant on only when every node runs the release, the private
  investigations switch (`salix_im.group_triage_private_investigation`) is
  on, and the organization passed the comparison with its older Slack triage
  or is our own trial.

  `:status` gives `slack_group_triage` (on or off), each source of the tenant
  with its switch and chats, whether it is an AI colleague's
  (`ai_colleague`), and the unsettled batches. The `:enable` dry run lists
  the sources and channels, with their switches, that the move copies from
  the older Slack triage in the same transaction; records that exist are
  kept, and a read before the switch fails moves nothing. If the post-commit
  status read fails after `apply: true` commits the switch, the raised error
  states that the switch already committed; run `:status` to verify before
  retrying. The copy reads each connect
  with a channel in `slack_triage_channels`. After the channel authority
  cutover (release migration `20260824000101`) that table is the older
  triage's only authority, so the copy is all it serves. `:groups` also
  reads every active Slack connect of the Groups named, which matters only
  where that cutover has not run. The `:disable` dry run gives the unsettled
  batches it ends and the AI colleagues' Slack sources
  (`ai_colleague_sources`).

  After a move off, the older Slack triage serves the tenant at once with its
  own channels, and Slack group triage keeps its sources and channels,
  inactive, for a later move on. Then:

    * A channel added only in Slack group triage is not in the older triage:
      add it there again if it should be watched.
    * An AI colleague's Slack channels have no unmentioned triage (the older
      triage does not serve its Group); direct messages, @-mentions, and
      existing participated or bound Task threads continue to route as before.
    * A private investigation that was running ends unanswered; its Task
      finishes by itself.
    * A wake already handed to an AI colleague's Router, such as a draft
      that waits for its lead's yes, may still be answered after the move
      off. The older triage does not serve that Group, so only the Router
      answers it.
  """
  def slack_group_triage(tenant_id, action, opts \\ [])
      when is_binary(tenant_id) and action in [:status, :enable, :disable] do
    unless SalixStore.SlackGroupTriage.valid_tenant?(tenant_id) do
      raise "Slack group triage refused: :invalid_tenant"
    end

    ensure_started = Keyword.get(opts, :ensure_started, &Application.ensure_all_started/1)
    {:ok, _} = ensure_started.(:salix_store)
    apply? = Keyword.get(opts, :apply, false) == true

    case {action, apply?} do
      {:status, _apply?} ->
        slack_group_triage_status!(tenant_id)

      {:enable, false} ->
        config =
          slack_group_triage!(
            SalixIM.GroupTriage.Slack.older_triage_config(
              tenant_id,
              Keyword.get(opts, :groups, [])
            ),
            "Slack group triage move preview"
          )

        %{
          tenant_id: tenant_id,
          slack_group_triage: slack_group_triage_on!(tenant_id),
          copies_sources:
            for(
              source <- config.sources,
              do: %{
                group_id: source.group_id,
                connect_id: source.connect_id,
                enabled: source.enabled,
                ai_colleague: ai_colleague!(tenant_id, source.group_id)
              }
            ),
          copies_chats:
            for(
              chat <- config.chats,
              do: %{connect_id: chat.connect_id, chat_id: chat.chat_id, enabled: chat.enabled}
            )
        }

      {:enable, true} ->
        slack_group_triage!(
          SalixIM.GroupTriage.Slack.enable_tenant(
            tenant_id,
            Keyword.take(opts, [:groups, :updated_by])
          ),
          "Slack group triage move"
        )

        post_commit_status!(tenant_id, :enable)

      {:disable, false} ->
        status = slack_group_triage_status!(tenant_id)

        Map.put(
          status,
          :ai_colleague_sources,
          Enum.count(status.sources, &(&1.ai_colleague and &1.enabled))
        )

      {:disable, true} ->
        slack_group_triage!(
          SalixIM.GroupTriage.Slack.disable_tenant(tenant_id),
          "Slack group triage move off"
        )

        post_commit_status!(tenant_id, :disable)
    end
  end

  defp post_commit_status!(tenant_id, action) do
    slack_group_triage_status!(tenant_id)
  rescue
    exception ->
      raise "Slack group triage #{action} already committed for #{tenant_id}, " <>
              "but post-commit status read failed (#{Exception.message(exception)}); " <>
              "run :status to verify before retrying"
  end

  defp slack_group_triage_status!(tenant_id) do
    summary =
      slack_group_triage!(
        SalixStore.SlackGroupTriage.tenant_summary(tenant_id),
        "Slack group triage read"
      )

    %{
      tenant_id: tenant_id,
      slack_group_triage: slack_group_triage_on!(tenant_id),
      sources:
        Enum.map(
          summary.sources,
          &Map.put(&1, :ai_colleague, ai_colleague!(tenant_id, &1.group_id))
        ),
      unsettled_batches: summary.unsettled_batches
    }
  end

  defp slack_group_triage_on!(tenant_id),
    do:
      slack_group_triage!(
        SalixIM.GroupTriage.Slack.rollout_status(tenant_id),
        "Slack group triage rollout read"
      )

  # A Group CFT marked an AI colleague's (`operator`); a Group that is gone is not.
  defp ai_colleague!(tenant_id, group_id) do
    case SalixIM.GroupDirectory.get_group(group_id, tenant_id) do
      {:ok, group} -> group["operator"] == true
      {:error, :not_found} -> false
      {:error, reason} -> raise "Slack group triage Group read failed: #{inspect(reason)}"
    end
  end

  defp slack_group_triage!(:ok, _operation), do: :ok
  defp slack_group_triage!({:ok, value}, _operation), do: value

  defp slack_group_triage!({:error, reason}, operation),
    do: raise("#{operation} refused: #{inspect(reason)}")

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

  def identity_audit(opts \\ []) do
    fix? = Keyword.get(opts, :fix, false)
    gate? = Keyword.get(opts, :confirm_no_writers, false)

    if fix? and not gate? do
      raise "refusing fix: true without confirm_no_writers: true — quiesce IM writers first"
    end

    {:ok, _} = Application.ensure_all_started(:salix_store)

    case ProviderIdentityAudit.run(fix: fix?, no_writer_gate: gate?) do
      {:ok, report} ->
        Enum.each(
          report.duplicate_groups,
          &IO.puts(ProviderIdentityAudit.format_duplicate(&1))
        )

        Enum.each(report.deprecated, fn entry ->
          IO.puts("deprecated key (#{entry.status}) #{entry.key} identity=#{entry.identity}")
        end)

        Enum.each(report.misaddressed_records, fn key ->
          IO.puts("misaddressed canonical (mutation-ineligible; unkeyed lookups scan): #{key}")
        end)

        IO.puts(
          "#{length(report.certified)} certified, #{length(report.deprecated)} deprecated, " <>
            "#{map_size(report.duplicate_groups)} duplicate group(s), " <>
            "#{length(report.misaddressed_records)} misaddressed record(s)"
        )

        enforce_clean_fix!(report, fix?)
        if Keyword.get(opts, :assert_clean, false), do: enforce_clean_audit!(report)
        :ok

      {:error, reason} ->
        raise "identity audit failed: #{inspect(reason)}"
    end
  end

  @doc """
  The "re-audit clean" gate: raises (→ nonzero `bin/comma eval` exit)
  while ANY deprecated key, unsettled duplicate group, or misaddressed
  canonical record remains — a misaddressed record is exactly the state
  the mutation path refuses to touch (round-12), so a corpus carrying
  one is not clean either. A restore/deploy step gated on this command
  cannot proceed on a corpus materialization could misbehave on.
  """
  def enforce_clean_audit!(report) do
    deprecated = length(report.deprecated)
    duplicates = map_size(report.duplicate_groups)
    misaddressed = length(report.misaddressed_records)

    if deprecated > 0 or duplicates > 0 or misaddressed > 0 do
      raise "audit not clean: #{deprecated} deprecated key(s), " <>
              "#{duplicates} unsettled duplicate group(s), " <>
              "#{misaddressed} misaddressed record(s)"
    end

    :ok
  end

  @doc """
  A fix that skipped keys (`changed > 0`) proves a writer was active
  inside the claimed no-writer window: the snapshot is partial, so the
  procedure must re-run from a fresh audit instead of proceeding.
  """
  def enforce_clean_fix!(report, fix? \\ true) do
    changed = Map.get(report, :changed, 0)

    if fix? and changed > 0 do
      raise "#{changed} key(s) changed under the audit — a writer was active during the " <>
              "no-writer window; re-run the audit + fix from scratch"
    end

    :ok
  end
end
