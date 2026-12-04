defmodule SalixIM.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # The scan-permit table is owned by THIS process — the
    # application-start callback process, which has application
    # lifetime (linked into the application master pair, hosting no
    # supervised work): occupancy can only vanish with the application
    # itself, never with any crashable worker (round-11 shape).
    SalixIM.ProviderIdentityScanLimiter.create_table!()
    SalixIM.Provider.Slack.AudiencePlacement.create_table!()
    SalixIM.Triage.SourceSpeakerLabels.create_table!()
    # Same ownership shape: the Triage admission-config table lets ingress read
    # a Runtime's static mode/namespace without a call into its mailbox.
    SalixIM.Triage.Runtime.create_table!()

    SystemsRuntime.Supervisor.start_link(children(),
      strategy: :one_for_one,
      name: SalixIM.Supervisor
    )
  end

  defp children do
    [
      SalixIM.ProviderIdentityScanLimiter,
      SalixIM.SlackUserProfileCache,
      SalixIM.ChatPresence.InstallationCache,
      SalixIM.Provider.Feishu.API,
      SalixIM.Provider.QQ.API,
      # Bare mentions may read history for 1.5 seconds. Saturation skips that read.
      {SystemsRuntime.TaskSupervisor, name: SalixIM.QQContextTasks, max_children: 32},
      SalixIM.Provider.Lark.API,
      # Inbound control commands run off the provider callback process: a
      # compaction can outlast the webhook ACK budget several times over.
      # Bounded, because a `compact` task waits through the dependency budget
      # and result settlement allowance: unbounded, a spammed chat would pile up parked
      # processes and staged control deliveries with no back-pressure. Over
      # the cap `start_child` returns `{:error, :max_children}`, which
      # `SalixIM.ControlCommand` turns into a reply to the sender.
      {SystemsRuntime.TaskSupervisor,
       name: SalixIM.ControlCommandTaskSupervisor,
       max_children: control_command_max_children(:control_command_max_children, 32)},
      # That reply needs its own pool: it is one bounded API call that never
      # parks, so it must not queue behind the long-running work it is
      # apologising for, and it must not run on the webhook process.
      {SystemsRuntime.TaskSupervisor,
       name: SalixIM.ControlCommandReplySupervisor,
       max_children: control_command_max_children(:control_command_reply_max_children, 64)},
      # Search hot admission is correctness-independent and must not share the
      # Conversation owner restart domain. A stalled projection database can
      # fill only this bounded pool; it cannot block or restart owners.
      {SystemsRuntime.TaskSupervisor,
       name: SalixIM.ConversationNotificationTasks, max_children: 64},
      {SystemsRuntime.TaskSupervisor,
       name: SalixIM.ConversationProjectionTasks, max_children: 64},
      # One bounded Slack call per delivered @-mention; over the cap the
      # :eyes: is skipped, never the delivery.
      {SystemsRuntime.TaskSupervisor, name: SalixIM.SlackMentionAckTasks, max_children: 64},
      # The same for a Feishu or Lark message for the bot (`OnIt`).
      {SystemsRuntime.TaskSupervisor, name: SalixIM.LarkMessageAckTasks, max_children: 64},
      # Question cards (`SalixIM.OpenQuestionCards`): the bell mark and the
      # close of a card a thread reply answers. Over the cap the card only
      # stays open.
      {SystemsRuntime.TaskSupervisor, name: SalixIM.QuestionCardTasks, max_children: 64},
      # Feishu and Lark directory syncs (`DirectorySnapshot`); a lookup never
      # waits for one. Over the cap a sync is asked for again by the next
      # lookup.
      {SystemsRuntime.TaskSupervisor, name: SalixIM.DirectorySyncTasks, max_children: 8},
      # Collaborative Task pre-wake classification (`SalixIM.CollaborationWakeGate`).
      # Over the cap an evaluation is skipped fail-closed to silent.
      {SystemsRuntime.TaskSupervisor, name: SalixIM.CollaborationWakeGateTasks, max_children: 32},
      conversation_owner_supervisor()
    ] ++
      conversation_recovery_children() ++
      station_task_watch_recovery_children() ++
      private_chat_status_children() ++
      lark_suite_progress_card_children() ++
      slack_router_status_children() ++
      slack_triage_clickhouse_patrol_children() ++
      conversation_archive_children() ++
      conversation_search_children() ++
      task_files_children() ++
      task_feed_children() ++
      provider_runtime_children() ++
      chat_presence_children() ++
      lark_socket_children() ++
      wecom_socket_children() ++
      slack_message_mirror_children() ++
      feishu_message_mirror_children() ++
      qq_message_record_children() ++
      lark_message_record_children() ++
      mention_reply_latency_children()
  end

  defp mention_reply_latency_children do
    if SystemsRuntime.get_env(:salix_im, :mention_reply_latency, true) do
      [SalixIM.MentionReplyLatency]
    else
      []
    end
  end

  defp conversation_recovery_children do
    if SystemsRuntime.get_env(:salix_im, :conversation_log_recovery, true) do
      [SalixIM.ConversationLogRecovery]
    else
      []
    end
  end

  # Starts the owners of active station Tasks after a node start, so their
  # watches are armed again. Needs the control database the station rows are
  # in; the test configuration turns it off and calls `sweep/1` itself.
  defp station_task_watch_recovery_children do
    enabled? = SystemsRuntime.get_env(:salix_im, :station_task_watch_recovery, true) != false
    repo? = SystemsRuntime.get_env(:salix_store, :start_repo, false)

    if enabled? and repo?, do: [SalixIM.StationTaskWatchRecovery], else: []
  end

  defp slack_triage_clickhouse_patrol_children do
    case {
      SystemsRuntime.get_env(:salix_im, :slack_triage_clickhouse_reader_mod),
      SystemsRuntime.get_env(:salix_im, :slack_triage_clickhouse_patrol, false)
    } do
      {reader, opts} when is_atom(reader) and is_list(opts) ->
        [{SalixIM.Triage.ClickHousePatrolWorker, Keyword.put_new(opts, :reader, reader)}]

      _disabled ->
        []
    end
  end

  # Tunable like every other bounded pool in the umbrella: the docs promise
  # back-pressure at this cap, and an operator must be able to move it without
  # a deploy.
  @doc false
  def control_command_max_children(key, default) do
    case SystemsRuntime.get_env(:salix_im, key, default) do
      n when is_integer(n) and n > 0 -> n
      :infinity -> :infinity
      _ -> default
    end
  end

  defp conversation_owner_supervisor do
    %{
      id: SalixIM.ConversationOwnerSupervisor,
      start:
        {Supervisor, :start_link,
         [
           conversation_owner_children(),
           [strategy: :rest_for_one, name: SalixIM.ConversationOwnerSupervisor]
         ]}
    }
  end

  defp conversation_owner_children do
    [
      {SystemsRuntime.Registry,
       keys: :unique, name: SalixIM.ConversationRegistry, partitions: System.schedulers_online()},
      {SystemsRuntime.DynamicSupervisor,
       name: SalixIM.ConversationFleetSup, strategy: :one_for_one}
    ]
  end

  defp slack_router_status_children do
    case SystemsRuntime.get_env(:salix_im, :slack_router_status, true) do
      false -> []
      _ -> [slack_router_status_supervisor()]
    end
  end

  defp private_chat_status_children do
    if SystemsRuntime.get_env(:salix_im, :private_chat_status, true) do
      children = [
        {SystemsRuntime.Registry, keys: :unique, name: SalixIM.PrivateChatStatusRegistry},
        {SystemsRuntime.DynamicSupervisor,
         name: SalixIM.PrivateChatStatusFleetSup, strategy: :one_for_one, max_children: 1_024},
        {SystemsRuntime.TaskSupervisor,
         name: SalixIM.PrivateChatStatusTaskSupervisor, max_children: 64}
      ]

      [
        %{
          id: SalixIM.PrivateChatStatusSupervisor,
          start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
        }
      ]
    else
      []
    end
  end

  defp lark_suite_progress_card_children do
    if SystemsRuntime.get_env(:salix_im, :lark_suite_progress_card, true) do
      children = [
        {SystemsRuntime.Registry, keys: :unique, name: SalixIM.LarkSuiteProgressCardRegistry},
        {SystemsRuntime.DynamicSupervisor,
         name: SalixIM.LarkSuiteProgressCardFleetSup, strategy: :one_for_one, max_children: 1_024},
        {SystemsRuntime.TaskSupervisor,
         name: SalixIM.LarkSuiteProgressCardTaskSupervisor, max_children: 64}
      ]

      [
        %{
          id: SalixIM.LarkSuiteProgressCardSupervisor,
          start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
        }
      ]
    else
      []
    end
  end

  defp conversation_search_children do
    enabled? = SystemsRuntime.get_env(:salix_im, :conversation_search_worker, true) != false
    repo? = SystemsRuntime.get_env(:salix_store, :start_repo, false)

    if enabled? and repo?,
      do: [SalixIM.ConversationSearchWorker, SalixIM.ConversationSearchDiscovery],
      else: []
  end

  defp task_files_children do
    enabled? = SystemsRuntime.get_env(:salix_im, :task_files_backfill, true) != false
    repo? = SystemsRuntime.get_env(:salix_store, :start_repo, false)
    if enabled? and repo?, do: [SalixIM.TaskFilesBackfill], else: []
  end

  defp task_feed_children do
    enabled? = SystemsRuntime.get_env(:salix_im, :task_feed_backfill, true) != false
    repo? = SystemsRuntime.get_env(:salix_store, :start_repo, false)
    if enabled? and repo?, do: [SalixIM.TaskFeedBackfill], else: []
  end

  defp conversation_archive_children do
    enabled? = SystemsRuntime.get_env(:salix_im, :conversation_archive_worker, true) != false
    repo? = SystemsRuntime.get_env(:salix_store, :start_repo, false)

    if enabled? and repo?, do: [SalixIM.ConversationArchiveWorker], else: []
  end

  defp slack_router_status_supervisor do
    children = [
      {SystemsRuntime.Registry,
       keys: :unique,
       name: SalixIM.SlackRouterStatusRegistry,
       partitions: System.schedulers_online()},
      {SystemsRuntime.DynamicSupervisor,
       name: SalixIM.SlackRouterStatusFleetSup, strategy: :one_for_one},
      {SystemsRuntime.TaskSupervisor, name: SalixIM.SlackRouterStatusTaskSupervisor}
    ]

    %{
      id: SalixIM.SlackRouterStatusSupervisor,
      start:
        {Supervisor, :start_link,
         [children, [strategy: :rest_for_one, name: SalixIM.SlackRouterStatusSupervisor]]}
    }
  end

  defp chat_presence_children do
    if SystemsRuntime.get_env(:salix_store, :start_repo, false) and
         SystemsRuntime.get_env(:salix_im, :chat_presence_worker, true) do
      [
        {SystemsRuntime.TaskSupervisor, name: SalixIM.ChatPresence.Tasks, max_children: 2},
        SalixIM.ChatPresence.Worker
      ]
    else
      []
    end
  end

  defp provider_runtime_children do
    case SystemsRuntime.get_env(:salix_im, :provider_runtime, true) do
      false -> []
      opts when is_list(opts) -> [{SalixIM.ProviderRuntime, opts}]
      _ -> [SalixIM.ProviderRuntime]
    end
  end

  # The long connections of Lark apps made by a scan. The registry and the
  # task supervisor always run, so a test can start a socket by hand; the
  # runtime that opens them follows `:lark_socket_runtime`.
  defp lark_socket_children do
    sockets = [
      {SystemsRuntime.Registry, keys: :unique, name: SalixIM.LarkSocketRegistry},
      {SystemsRuntime.DynamicSupervisor,
       name: SalixIM.LarkSocketSupervisor, strategy: :one_for_one},
      {SystemsRuntime.TaskSupervisor, name: SalixIM.LarkSocketTaskSupervisor}
    ]

    runtime =
      case SystemsRuntime.get_env(:salix_im, :lark_socket_runtime, true) do
        false -> []
        opts when is_list(opts) -> [{SalixIM.LarkSocketRuntime, opts}]
        _ -> [SalixIM.LarkSocketRuntime]
      end

    [
      %{
        id: SalixIM.LarkSocketSupervisor.Root,
        start:
          {Supervisor, :start_link,
           [sockets ++ runtime, [strategy: :rest_for_one, name: SalixIM.LarkSocketRoot]]}
      }
    ]
  end

  # The long connections of WeCom AI bots. The `:pg` scope, the registry and
  # the task supervisor always run, so a send reaches a socket on any node
  # and a test can start a socket by hand; the runtime that opens them
  # follows `:wecom_socket_runtime`.
  defp wecom_socket_children do
    sockets = [
      %{id: SalixIM.WeComPG, start: {:pg, :start_link, [SalixIM.WeComPG]}},
      {SystemsRuntime.Registry, keys: :unique, name: SalixIM.WeComSocketRegistry},
      {SystemsRuntime.DynamicSupervisor,
       name: SalixIM.WeComSocketSupervisor, strategy: :one_for_one},
      {SystemsRuntime.TaskSupervisor, name: SalixIM.WeComSocketTaskSupervisor}
    ]

    runtime =
      case SystemsRuntime.get_env(:salix_im, :wecom_socket_runtime, true) do
        false -> []
        opts when is_list(opts) -> [{SalixIM.WeComSocketRuntime, opts}]
        _ -> [SalixIM.WeComSocketRuntime]
      end

    [
      %{
        id: SalixIM.WeComSocketSupervisor.Root,
        start:
          {Supervisor, :start_link,
           [sockets ++ runtime, [strategy: :rest_for_one, name: SalixIM.WeComSocketRoot]]}
      }
    ]
  end

  # The two Slack mirror writers run wherever the mirror has a store to write
  # to, one of each per Pod. Neither holds correctness: the outbox and the
  # backfill ledger in PostgreSQL decide what is written and by whom, so a
  # second Pod is more throughput and not a conflict. Each drains or walks in
  # a Task under its own supervisor so a raising write reschedules rather
  # than restarting the scheduler.
  defp slack_message_mirror_children do
    workers? = SystemsRuntime.get_env(:salix_im, :slack_message_mirror_workers, true) != false

    if workers? and SalixIM.SlackMessageMirror.enabled?() do
      [
        {SystemsRuntime.TaskSupervisor,
         name: SalixIM.SlackMessageMirror.OutboxDrainer.task_supervisor_name()},
        SalixIM.SlackMessageMirror.OutboxDrainer,
        {SystemsRuntime.TaskSupervisor,
         name: SalixIM.SlackMessageMirror.BackfillRunner.task_supervisor_name()},
        SalixIM.SlackMessageMirror.BackfillRunner
      ]
    else
      []
    end
  end

  # The Feishu mirror writers follow the same rule as the Slack ones above.
  defp feishu_message_mirror_children do
    workers? = SystemsRuntime.get_env(:salix_im, :feishu_message_mirror_workers, true) != false

    if workers? and SalixIM.FeishuMessageMirror.enabled?() do
      [
        {SystemsRuntime.TaskSupervisor,
         name: SalixIM.FeishuMessageMirror.OutboxDrainer.task_supervisor_name()},
        SalixIM.FeishuMessageMirror.OutboxDrainer,
        {SystemsRuntime.TaskSupervisor,
         name: SalixIM.FeishuMessageMirror.BackfillRunner.task_supervisor_name()},
        SalixIM.FeishuMessageMirror.BackfillRunner
      ]
    else
      []
    end
  end

  defp lark_message_record_children do
    workers? = SystemsRuntime.get_env(:salix_im, :lark_message_record_workers, true) != false

    if workers? and SalixIM.LarkMessageRecord.enabled?() do
      [
        {SystemsRuntime.TaskSupervisor,
         name: SalixIM.LarkMessageRecord.OutboxDrainer.task_supervisor_name()},
        SalixIM.LarkMessageRecord.OutboxDrainer,
        {SystemsRuntime.TaskSupervisor,
         name: SalixIM.LarkMessageRecord.BackfillRunner.task_supervisor_name()},
        SalixIM.LarkMessageRecord.BackfillRunner
      ]
    else
      []
    end
  end

  defp qq_message_record_children do
    workers? = SystemsRuntime.get_env(:salix_im, :qq_message_record_workers, true) != false

    if workers? and SalixIM.QQMessageRecord.enabled?() do
      [
        {SystemsRuntime.TaskSupervisor,
         name: SalixIM.QQMessageRecord.OutboxDrainer.task_supervisor_name()},
        SalixIM.QQMessageRecord.OutboxDrainer
      ]
    else
      []
    end
  end
end
