defmodule SalixIM.TaskCardProjection do
  @moduledoc """
  Provider-neutral projection of one Task Conversation onto a native Task card.

  A Task card is a provider Participant with `role_label: "task_card"`. Its
  payload holds the projected title, lifecycle, latest public output and a
  bounded window of recent visible messages. Conversation lifecycle remains
  authoritative. Each provider adapter owns only its message address, write
  evidence and native layout: `SalixIM.SlackTaskCard`,
  `SalixIM.FeishuTaskCard` and `SalixIM.LarkTaskCard`.

  ## Thread rollup

  Tasks of one Router that answer the same provider thread share one card.
  The thread is the Task's server-written `source_refs["task_reply_source"]`.
  The first Task of the thread keeps its card: the anchor. A later Task of
  the thread gets a member card Participant that never writes to the
  provider. Each member delivery that changes the member's row appends one
  `provider.output` event to the anchor card Participant
  (`forward_rollup/2`). The anchor applies rows in its own delivery order and
  renders all Tasks as one compact card. Only the anchor's delivery stream
  writes the provider message, so receipts, ordering and quarantine stay
  those of one card.

  Bounds: `rollup_anchor/3` reads one page of at most 20 active Tasks of
  the Group and the participant pages of at most 12 of them. An anchor keeps
  at most 32 member rows and renders at most 12 rows. A thread whose Tasks
  are outside that page gets no rollup: a later Task posts its own card. Two
  Tasks created at the same time can each see no card yet and post two
  cards.
  """

  alias SalixIM.{AgentModelLabel, ConversationMessage, Conversations, ConversationServer}

  import SalixIM.Provider.Util, only: [int_or: 2, str: 1]

  @projection_version 2
  @projections ~w(slack_task_card feishu_task_card lark_task_card)
  @providers ~w(slack feishu lark)
  @lifecycles ~w(active ready_for_review completed failed cancelled escalated)
  @terminal ~w(completed failed cancelled)
  @content_limit 2_500
  @timeline_entry_limit 1_200
  @timeline_details_limit 2
  @timeline_window_limit 3
  @initial_timeline_scan_limit 200

  @rollup_candidate_limit 20
  @rollup_member_limit 32
  @rollup_render_limit 12
  @rollup_summary_chars 140
  @rollup_participant_page 100
  @pull_request_url ~r{https://github\.com/[^\s<>()\[\]]+/pull/\d+}

  def projection_version, do: @projection_version
  def lifecycles, do: @lifecycles

  @doc "True for any provider's Task-card projection payload."
  def projection?(payload) when is_map(payload), do: payload["projection"] in @projections
  def projection?(_payload), do: false

  @doc """
  Merge a delivery receipt into the Participant. A quarantined card keeps its
  payload: a late or in-flight write cannot clear the quarantine.
  """
  def merge_participant_receipt(
        %{"payload" => %{"projection" => projection, "blocked_reason" => reason}} = participant,
        _receipt
      )
      when projection in @projections and is_binary(reason) and reason != "",
      do: participant

  def merge_participant_receipt(participant, receipt), do: Map.merge(participant, receipt)

  def participant?(%{
        "actor_type" => "provider",
        "provider" => provider,
        "role_label" => "task_card"
      })
      when provider in @providers,
      do: true

  def participant?(_participant), do: false

  def output_message?(message, primary_pid \\ nil)

  def output_message?(%{"actor_type" => "agent"} = message, primary_pid) do
    str(message["role_label"]) != "delegator" and
      projectable_card_message?(message, primary_pid)
  end

  def output_message?(_message, _primary_pid), do: false

  @doc """
  Canonical eligibility predicate for Task card timeline and output projection
  (initial build, incremental `advance/2`, `refresh/2` rebuild/repair, and `output/1`).
  Excludes `peer_handoff` messages and non-primary worker messages lacking
  `explicit_router_mention == true`.
  """
  def projectable_card_message?(message, _primary_pid \\ nil) when is_map(message) do
    timeline_message?(message) and
      get_in(message, ["metadata", "peer_handoff"]) != true
  end

  def timeline_message?(%{"actor_type" => actor_type} = message)
      when actor_type in ["agent", "user", "provider_user"] do
    String.trim(ConversationMessage.text_content(message["content"])) != "" and
      get_in(message, ["metadata", "message_type"]) != "task_command" and
      nonempty_audience?(message["delivery_filter"]) and
      nonempty_audience?(message["mentions"])
  end

  def timeline_message?(_message), do: false

  @doc "The Conversation tail sequence that a new card has already projected."
  def tail_seq(conversation),
    do: max(int_or(conversation["message_tail_seq"] || conversation["message_count"], 0), 0)

  @doc """
  The projection fields of a new card, through the Conversation tail. The
  caller adds the provider address and the card identity.
  """
  def initial_payload(conversation) do
    tail_seq = tail_seq(conversation)
    primary_pid = primary_worker_participant_id(conversation)

    with {:ok, output} <- initial_output(conversation, primary_pid),
         {:ok, recent_messages} <-
           recent_messages_through(
             conversation["agent_group_id"],
             conversation["conversation_id"],
             tail_seq,
             primary_pid
           ) do
      {:ok,
       %{
         "title" => title(conversation["title"]),
         "lifecycle" => lifecycle(conversation["status"], "active"),
         "projection_version" => @projection_version,
         "recent_messages" => recent_messages,
         "recent_messages_through_seq" => tail_seq,
         "render_repair_required" => true,
         "output" => output
       }
       |> then(
         &if(is_binary(primary_pid) and primary_pid != "",
           do: Map.put(&1, "primary_worker_participant_id", primary_pid),
           else: &1
         )
       )
       |> put_model_label(
         AgentModelLabel.resolve(
           conversation["task_worker_agent_id"],
           task_session_model(conversation),
           conversation: conversation
         )
       )
       |> Map.put("surface_kind", "task_card")}
    end
  end

  @doc """
  Rebuild the recent-message window through the delivery boundary. A missed
  or reordered delivery cannot leave the visible window stale.
  """
  def refresh(
        payload,
        %{"agent_group_id" => group_id, "conversation_id" => conversation_id} = rec
      ) do
    boundary_seq = int_or(rec["message_seq"] || rec["conversation_message_tail_seq"], -1)
    primary_pid = payload["primary_worker_participant_id"] || primary_worker_participant_id(rec)
    model_refresh_only? = get_in(rec, ["message_metadata", "task_card_model_refresh"]) == true

    with true <- boundary_seq >= 0,
         {:ok, recent_messages} <-
           recent_messages_through(group_id, conversation_id, boundary_seq, primary_pid) do
      refreshed =
        payload
        |> Map.delete("details")
        |> Map.put("render_repair_required", false)
        |> Map.put("recent_messages", recent_messages)
        |> Map.put("recent_messages_through_seq", boundary_seq)
        |> then(
          &if(is_binary(primary_pid) and primary_pid != "",
            do: Map.put(&1, "primary_worker_participant_id", primary_pid),
            else: &1
          )
        )

      refresh_reported_model_label(
        refreshed,
        group_id,
        conversation_id,
        primary_pid,
        model_refresh_only?
      )
    else
      false -> {:error, :invalid_task_card_projection_boundary}
      {:error, _reason} = error -> error
    end
  end

  def refresh(_payload, _rec), do: {:error, :invalid_task_card_projection_boundary}

  @doc "Apply one delivery record to the projection."
  def advance(payload, rec) do
    payload = normalize(payload)
    next_lifecycle = lifecycle(rec["conversation_status"], payload["lifecycle"])
    message_text = rec["message_content"] |> ConversationMessage.text_content() |> String.trim()
    metadata = rec["message_metadata"] || %{}
    primary_pid = payload["primary_worker_participant_id"]
    projectable? = delivery_projectable?(rec, message_text, primary_pid)

    recent_messages =
      append_recent_message(payload["recent_messages"], rec, message_text, projectable?)

    next_output =
      cond do
        metadata["task_command"] == true ->
          ""

        payload["lifecycle"] in @terminal and next_lifecycle == payload["lifecycle"] ->
          payload["output"]

        rec["source_actor_type"] == "agent" and str(rec["source_role_label"]) != "delegator" and
          message_text != "" and projectable? ->
          bounded_content(message_text)

        true ->
          payload["output"]
      end

    payload
    |> Map.put("title", title(rec["conversation_title"]))
    |> Map.put("lifecycle", next_lifecycle)
    |> Map.put("recent_messages", recent_messages)
    |> Map.put(
      "recent_messages_through_seq",
      max(
        int_or(payload["recent_messages_through_seq"], 0),
        max(int_or(rec["message_seq"] || rec["conversation_message_tail_seq"], 0), 0)
      )
    )
    |> Map.put("output", next_output)
    |> Map.put("surface_kind", "task_card")
    |> advance_rollup(metadata["task_card_rollup_row"])
  end

  @doc "Canonical recent-message window: valid entries, unique, ordered and bounded."
  def normalize(payload) do
    recent_messages =
      payload["recent_messages"]
      |> List.wrap()
      |> Enum.map(&normalize_recent_message/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1["seq"])
      |> Enum.sort_by(& &1["seq"])
      |> Enum.take(-@timeline_window_limit)

    payload
    |> Map.delete("details")
    |> Map.put("recent_messages", recent_messages)
    |> Map.put(
      "recent_messages_through_seq",
      max(int_or(payload["recent_messages_through_seq"], 0), 0)
    )
  end

  @doc "Model line and the earlier timeline entries, shown above the output."
  def details(payload) do
    [model_line(payload), timeline_details(payload)]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
    |> bounded_content()
  end

  @doc "The newest timeline entry, shown as the card output."
  def output(%{"recent_messages" => [_ | _] = messages}) do
    messages
    |> List.last()
    |> Map.fetch!("text")
    |> timeline_text()
  end

  def output(_payload), do: ""

  @doc "Display status and label for a lifecycle."
  def status("active"), do: {"in_progress", "Work in progress"}
  def status("ready_for_review"), do: {"complete", "Ready for review"}
  def status("completed"), do: {"complete", "Completed"}
  def status("failed"), do: {"error", "Failed"}
  def status("cancelled"), do: {"error", "Cancelled"}
  def status("escalated"), do: {"error", "Needs attention"}

  def title(value),
    do: value |> str() |> String.slice(0, 200) |> then(&if(&1 == "", do: "Task", else: &1))

  def bounded_content(value),
    do: value |> str() |> String.trim() |> String.slice(0, @content_limit)

  def lifecycle(value, fallback),
    do: if(str(value) in @lifecycles, do: str(value), else: fallback)

  defp initial_output(
         %{"task_public_output_message_id" => message_id} = conversation,
         primary_pid
       )
       when is_binary(message_id) do
    case Conversations.get_group_conversation_message(
           conversation["agent_group_id"],
           conversation["conversation_id"],
           message_id
         ) do
      {:ok, message} ->
        if projectable_card_message?(message, primary_pid) do
          {:ok,
           message["content"]
           |> ConversationMessage.text_content()
           |> String.trim()
           |> bounded_content()}
        else
          {:ok, ""}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp initial_output(_conversation, _primary_pid), do: {:ok, ""}

  defp recent_messages_through(_group_id, _conversation_id, 0, _primary_pid), do: {:ok, []}

  defp recent_messages_through(group_id, conversation_id, boundary_seq, primary_pid)
       when is_integer(boundary_seq) and boundary_seq > 0 do
    case Conversations.list_group_conversation_messages(group_id, conversation_id,
           after_seq: max(boundary_seq - @initial_timeline_scan_limit, 0),
           limit: @initial_timeline_scan_limit
         ) do
      {:ok, messages} ->
        {:ok,
         messages
         |> Enum.filter(&(int_or(&1["seq"], 0) <= boundary_seq))
         |> Enum.filter(&projectable_card_message?(&1, primary_pid))
         |> Enum.take(-@timeline_window_limit)
         |> Enum.map(&recent_message/1)}

      {:error, _reason} = error ->
        error
    end
  end

  defp append_recent_message(recent_messages, rec, text, projectable?) do
    message = if projectable?, do: recent_message(rec, text)

    case message do
      nil ->
        recent_messages

      message ->
        recent_messages
        |> Enum.reject(&(&1["seq"] == message["seq"]))
        |> Kernel.++([message])
        |> Enum.sort_by(& &1["seq"])
        |> Enum.take(-@timeline_window_limit)
    end
  end

  defp recent_message(message) do
    %{
      "seq" => message["seq"],
      "role" => timeline_role(message["actor_type"], message["role_label"]),
      "text" => timeline_text(message["content"])
    }
  end

  defp recent_message(%{"message_seq" => seq} = rec, text)
       when is_integer(seq) and seq > 0 and text != "" do
    %{
      "seq" => seq,
      "role" => timeline_role(rec["source_actor_type"], rec["source_role_label"]),
      "text" => timeline_text(text)
    }
  end

  defp recent_message(_rec, _text), do: nil

  defp normalize_recent_message(%{"seq" => seq, "role" => role, "text" => text})
       when is_integer(seq) and seq > 0 and role in ["Router", "Worker", "User"] and
              is_binary(text) do
    case timeline_text(text) do
      "" -> nil
      text -> %{"seq" => seq, "role" => role, "text" => text}
    end
  end

  defp normalize_recent_message(_message), do: nil

  @doc "The `Model: <label>` line, or an empty string."
  def model_line(payload) do
    case str(payload["model_label"]) do
      "" -> ""
      label -> "Model: " <> label
    end
  end

  @doc """
  Triggers a Task-card refresh delivery for each active, non-rollup,
  non-quarantined Task card Participant of a Task Conversation when its
  primary CMFT Worker reports turn usage. The actual model label is read from
  `cmft_turn_usages` during `refresh/2`.
  """
  def refresh_model_label(group_id, conversation_id, report_id \\ nil, opts \\ [])

  def refresh_model_label(group_id, conversation_id, report_id, opts)
      when is_binary(group_id) and group_id != "" and is_binary(conversation_id) and
             conversation_id != "" and is_list(opts) do
    session_id = Keyword.get(opts, :session_id)

    with :ok <- verify_primary_worker_session(group_id, conversation_id, session_id),
         {:ok, %{"participants" => participants}} <-
           Conversations.list_group_conversation_participants(group_id, conversation_id,
             limit: @rollup_participant_page
           ) do
      suffix =
        case str(report_id) do
          "" -> "refresh"
          id -> id
        end

      participants
      |> Enum.filter(&participant?/1)
      |> Enum.each(fn participant ->
        payload = participant["payload"] || %{}

        if not rollup?(payload) and not rollup_member?(payload) and
             str(payload["blocked_reason"]) == "" do
          _ =
            ConversationServer.send_provider_participant_message(
              group_id,
              conversation_id,
              participant["participant_id"],
              %{
                "idempotency_key" =>
                  "task-card-model:" <> participant["participant_id"] <> ":" <> suffix,
                "content" => "Task card model refresh",
                "metadata" => %{"task_card_model_refresh" => true}
              }
            )
        end
      end)

      :ok
    else
      _ -> :ok
    end
  end

  def refresh_model_label(_group_id, _conversation_id, _report_id, _opts), do: :ok

  defp verify_primary_worker_session(group_id, conversation_id, session_id)
       when is_binary(session_id) and session_id != "" do
    with {:ok, participant} <-
           ConversationServer.get_group_conversation_participant_by_session(
             group_id,
             conversation_id,
             session_id
           ),
         true <- SalixIM.TaskSessionSlots.primary_worker?(participant) do
      :ok
    else
      _ -> :skip
    end
  end

  defp verify_primary_worker_session(_group_id, _conversation_id, _session_id), do: :ok

  defp refresh_reported_model_label(
         payload,
         group_id,
         conversation_id,
         primary_pid,
         model_refresh_only?
       )
       when is_binary(primary_pid) and primary_pid != "" do
    if rollup?(payload) or rollup_member?(payload) do
      {:ok, payload}
    else
      mod = SystemsRuntime.get_env(:salix_im, :cmft_model_label_mod)

      cmft_result =
        if is_atom(mod) and not is_nil(mod) and Code.ensure_loaded?(mod) and
             function_exported?(mod, :resolve_reported_worker_model_label, 3) do
          try do
            case mod.resolve_reported_worker_model_label(group_id, conversation_id, primary_pid) do
              {:ok, label} when is_binary(label) ->
                case label |> String.trim() |> String.slice(0, 80) do
                  "" -> :keep
                  trimmed -> {:ok, Map.put(payload, "model_label", trimmed)}
                end

              {:error, reason} when model_refresh_only? ->
                {:error, {:cmft_model_label_unavailable, reason}}

              {:error, _reason} ->
                :keep

              :passthrough ->
                :passthrough

              _ ->
                :keep
            end
          rescue
            error ->
              if model_refresh_only?,
                do: {:error, {:cmft_model_label_unavailable, Exception.message(error)}},
                else: :keep
          catch
            :exit, reason ->
              if model_refresh_only?,
                do: {:error, {:cmft_model_label_unavailable, reason}},
                else: :keep
          end
        else
          :passthrough
        end

      case cmft_result do
        {:ok, _updated} = ok ->
          ok

        {:error, _reason} = error ->
          error

        :keep ->
          {:ok, payload}

        :passthrough when model_refresh_only? ->
          {:ok, payload}

        :passthrough ->
          {:ok,
           refresh_salix_worker_model_label(payload, group_id, conversation_id, primary_pid, mod)}
      end
    end
  end

  defp refresh_reported_model_label(
         payload,
         _group_id,
         _conversation_id,
         _primary_pid,
         _model_refresh_only?
       ),
       do: {:ok, payload}

  # On ordinary non-CMFT Salix Task deliveries, re-resolve the primary Worker's
  # effective model label so already-posted Task cards reflect live
  # `default_task_model` changes. CMFT-managed Tasks (including when usage reads
  # return `{:ok, nil}` or `{:error, :cft_unavailable}`), Station, and sandbox
  # cards preserve their existing label.
  defp refresh_salix_worker_model_label(payload, group_id, conversation_id, primary_pid, mod) do
    with {:ok, conversation} <-
           Conversations.get_group_conversation_record(group_id, conversation_id),
         true <- is_nil(conversation["runs_on"]),
         {:ok, participant} <-
           Conversations.get_group_conversation_participant(
             group_id,
             conversation_id,
             primary_pid
           ),
         true <-
           participant["actor_type"] == "agent" and participant["role_label"] == "worker" and
             not SalixIM.TaskConversationInput.station_worker?(participant),
         agent_id when is_binary(agent_id) and agent_id != "" <-
           participant["agent_id"] || conversation["task_worker_agent_id"],
         {:ok, agent} <- SalixIM.GroupDirectory.get_agent(agent_id),
         true <- is_nil(agent["station_binding"]),
         false <- cmft_managed_task?(mod, conversation, agent),
         label when is_binary(label) and label != "" <-
           AgentModelLabel.resolve(
             agent_id,
             get_in(participant, ["payload", "session_model"]),
             conversation: conversation
           ) do
      Map.put(payload, "model_label", label)
    else
      _ -> payload
    end
  end

  defp cmft_managed_task?(mod, conversation, agent) do
    if is_atom(mod) and not is_nil(mod) and Code.ensure_loaded?(mod) and
         not triage_investigation?(conversation) do
      cond do
        function_exported?(mod, :cmft_managed_group?, 1) ->
          mod.cmft_managed_group?(conversation["agent_group_id"]) == true

        function_exported?(mod, :resolve_worker_model_label, 2) ->
          mod.resolve_worker_model_label(conversation, agent) != :passthrough

        true ->
          false
      end
    else
      false
    end
  rescue
    _ -> true
  catch
    _, _ -> true
  end

  defp triage_investigation?(conversation) do
    get_in(conversation, ["metadata", "triage_investigation"]) == true or
      is_map(get_in(conversation, ["source_refs", "triage_investigation"]))
  end

  @loop_fields ~w(trigger status paused_by ended_reason next_run_at last_run_at run_count updated_at)

  @doc """
  Puts the Task's Background Loop on the card payload: its trigger, status,
  next and last run, run count and why it stopped, read once per card
  delivery by Group and Task (`SalixStore.Loops.list_by_tasks/2`, indexed;
  a Task has at most one Loop). A Task without one drops the field; a failed
  read keeps what the card had. The Loop's own error text stays off the
  card, which people outside the team read: only whether it failed.

  The card shows the Loop as of the Task's latest delivery: a Loop that
  stops without a Task message shows as stopped at the next one.

  Its times are in the Loop's cron timezone, else in the requester's
  timezone the Task keeps: their device timezone, else the one the Router
  stated when it created the Task (`requester_timezone`), else UTC. An
  `every_minutes` trigger has no timezone: it is not needed to compute it.
  """
  def put_loop(
        payload,
        %{"agent_group_id" => group_id, "conversation_id" => conversation_id} = rec
      )
      when is_binary(group_id) and is_binary(conversation_id) do
    case SalixStore.Loops.list_by_tasks(group_id, [conversation_id]) do
      {:ok, []} ->
        Map.delete(payload, "loop")

      {:ok, [loop | _]} ->
        facts =
          loop
          |> Map.take(@loop_fields)
          |> Map.put("failed", loop_failed?(loop))
          |> Map.put("requester_timezone", requester_timezone(rec))
          |> Map.reject(fn {_key, value} -> is_nil(value) end)

        Map.put(payload, "loop", facts)

      _unavailable ->
        payload
    end
  end

  def put_loop(payload, _rec), do: payload

  defp requester_timezone(rec) do
    Enum.find(
      [rec["conversation_origin_timezone"], rec["conversation_stated_timezone"]],
      &known_zone?/1
    )
  end

  defp known_zone?(zone),
    do: is_binary(zone) and zone != "" and match?({:ok, _}, DateTime.now(zone))

  # A Loop keeps the diagnostic of a fault it restarted from, so its
  # `failure` alone does not say how it stopped: a later clean exit keeps it.
  # Only a failed Loop or a non-zero exit is an error.
  defp loop_failed?(%{"status" => "failed"}), do: true

  defp loop_failed?(%{"status" => "paused", "paused_by" => "exited", "exit_code" => code}),
    do: is_integer(code) and code != 0

  defp loop_failed?(_loop), do: false

  @doc """
  The card's status while its Task is open and its Loop does not run:
  `{"error", "Loop stopped"}` for a Loop that stays stopped until someone
  acts (an error, its run budget, the active Loop quota, an unreachable
  Task), `{"pending", "Loop paused"}` for one paused on purpose, waiting for
  its device, or whose program finished. Nil while the Loop runs or without
  one.
  """
  def loop_status(%{"loop" => %{"status" => status} = loop})
      when status in ["paused", "failed"] do
    if loop_needs_attention?(loop),
      do: {"error", "Loop stopped"},
      else: {"pending", "Loop paused"}
  end

  def loop_status(_payload), do: nil

  defp loop_needs_attention?(%{"status" => "failed"}), do: true
  defp loop_needs_attention?(%{"failed" => true}), do: true

  defp loop_needs_attention?(%{"paused_by" => paused_by}),
    do: paused_by in ["budget", "quota", "undeliverable"]

  defp loop_needs_attention?(_loop), do: false

  @doc """
  The card's Loop line: how often it runs, the next and last run in its
  timezone, how many runs, or why it stopped or ended. Empty without a Loop.
  """
  def loop_line(%{"loop" => %{} = loop} = payload) do
    tz = loop_timezone(loop)
    runs = runs_text(loop["run_count"])

    case loop["status"] do
      "pending" ->
        join_loop(["Loop starting", cadence(loop["trigger"])])

      status when status in ["paused", "failed"] ->
        {_status, label} = loop_status(payload)

        join_loop([
          "#{label} #{loop_time(loop["updated_at"], tz)} (#{tz}): #{stop_reason(loop)}",
          runs
        ])

      "ended" ->
        join_loop(["Loop ended: #{end_reason(loop["ended_reason"])}", runs])

      _active ->
        join_loop([
          "Loop",
          cadence(loop["trigger"]),
          if(is_integer(loop["next_run_at"]),
            do: "next run #{loop_time(loop["next_run_at"], tz)} (#{tz})"
          ),
          if(is_integer(loop["last_run_at"]),
            do: "last run #{loop_time(loop["last_run_at"], tz)}"
          ),
          runs
        ])
    end
  end

  def loop_line(_payload), do: ""

  defp join_loop(parts), do: parts |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")

  defp cadence(%{"every_minutes" => minutes}) when is_integer(minutes), do: "every #{minutes} min"
  defp cadence(%{"cron" => _cron}), do: "on a schedule"
  defp cadence(_event_trigger), do: "runs on events"

  defp loop_timezone(loop) do
    Enum.find(
      [get_in(loop, ["trigger", "timezone"]), loop["requester_timezone"]],
      "UTC",
      &known_zone?/1
    )
  end

  defp runs_text(1), do: "1 run"
  defp runs_text(count) when is_integer(count) and count > 1, do: "#{count} runs"
  defp runs_text(_count), do: nil

  defp stop_reason(%{"failed" => true}), do: "it stopped after an error"
  defp stop_reason(%{"status" => "failed"}), do: "it stopped after an error"
  defp stop_reason(%{"paused_by" => "exited"}), do: "its program finished"
  defp stop_reason(%{"paused_by" => "user"}), do: "someone paused it"
  defp stop_reason(%{"paused_by" => "device:" <> _}), do: "waiting for its device to connect"
  defp stop_reason(%{"paused_by" => "archive"}), do: "the Task was archived"
  defp stop_reason(%{"paused_by" => "budget"}), do: "its run budget ran out"
  defp stop_reason(%{"paused_by" => "quota"}), do: "too many Loops are active"
  defp stop_reason(%{"paused_by" => "undeliverable"}), do: "its Task could not be reached"
  defp stop_reason(_loop), do: "paused"

  defp end_reason("max_runs"), do: "it reached its run limit"
  defp end_reason("ends_at"), do: "it reached its end time"
  defp end_reason("cancelled"), do: "it was cancelled"
  defp end_reason(_reason), do: "it finished"

  @weekdays ~w(Mon Tue Wed Thu Fri Sat Sun)

  defp loop_time(ms, tz) when is_integer(ms) do
    with {:ok, utc} <- DateTime.from_unix(ms, :millisecond),
         {:ok, local} <- DateTime.shift_zone(utc, tz) do
      Enum.at(@weekdays, Date.day_of_week(local) - 1) <> Calendar.strftime(local, " %m-%d %H:%M")
    else
      _ -> "?"
    end
  end

  defp loop_time(_ms, _tz), do: "?"

  @doc """
  The Task Session's own model choice (`SalixAgent.ModelChoice`), kept on the
  Worker participant, or nil when the Session follows its Agent.
  """
  def task_session_model(%{
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "task_worker_agent_id" => agent_id
      })
      when is_binary(agent_id) and agent_id != "" do
    with {:ok, %{"participant_id" => participant_id}} <-
           ConversationServer.get_group_conversation_primary_worker_identity(
             group_id,
             conversation_id,
             agent_id
           ),
         {:ok, participant} <-
           Conversations.get_group_conversation_participant(
             group_id,
             conversation_id,
             participant_id
           ) do
      get_in(participant, ["payload", "session_model"])
    else
      _ -> nil
    end
  end

  def task_session_model(_conversation), do: nil

  defp primary_worker_participant_id(%{
         "agent_group_id" => group_id,
         "conversation_id" => conversation_id,
         "task_worker_agent_id" => agent_id
       })
       when is_binary(group_id) and is_binary(conversation_id) and is_binary(agent_id) and
              agent_id != "" do
    case ConversationServer.get_group_conversation_primary_worker_identity(
           group_id,
           conversation_id,
           agent_id
         ) do
      {:ok, %{"participant_id" => participant_id}} -> participant_id
      _ -> nil
    end
  end

  defp primary_worker_participant_id(%{
         "agent_group_id" => group_id,
         "conversation_id" => conversation_id
       })
       when is_binary(group_id) and is_binary(conversation_id) do
    case ConversationServer.get_group_conversation_task_worker_identities(
           group_id,
           conversation_id
         ) do
      {:ok, %{"primary" => %{"participant_id" => participant_id}}} -> participant_id
      _ -> nil
    end
  end

  defp primary_worker_participant_id(_record), do: nil

  @doc """
  The primary Worker Participant's `session_id` for a Task Conversation, or nil.
  """
  def primary_worker_session_id(
        %{"agent_group_id" => group_id, "conversation_id" => conversation_id} = conversation
      )
      when is_binary(group_id) and group_id != "" and is_binary(conversation_id) and
             conversation_id != "" do
    with pid when is_binary(pid) and pid != "" <- primary_worker_participant_id(conversation),
         {:ok, participant} <-
           Conversations.get_group_conversation_participant(group_id, conversation_id, pid),
         session_id when is_binary(session_id) and session_id != "" <-
           get_in(participant, ["payload", "session_id"]) do
      session_id
    else
      _ -> nil
    end
  end

  def primary_worker_session_id(_conversation), do: nil

  defp put_model_label(payload, ""), do: payload
  defp put_model_label(payload, label), do: Map.put(payload, "model_label", label)

  defp timeline_details(%{"recent_messages" => [_ | _] = messages}) do
    messages
    |> Enum.drop(-1)
    |> Enum.take(-@timeline_details_limit)
    |> Enum.map_join("\n\n", &"#{&1["role"]}: #{timeline_detail_text(&1["text"])}")
    |> bounded_content()
  end

  defp timeline_details(_payload), do: ""

  defp timeline_role("agent", "delegator"), do: "Router"
  defp timeline_role("agent", _role), do: "Worker"
  defp timeline_role(actor_type, _role) when actor_type in ["user", "provider_user"], do: "User"
  defp timeline_role(_actor_type, _role), do: "User"

  defp timeline_text(content) do
    content
    |> ConversationMessage.text_content()
    |> String.trim()
  end

  defp timeline_detail_text(content),
    do: content |> timeline_text() |> String.slice(0, @timeline_entry_limit)

  defp delivery_projectable?(rec, text, primary_pid) do
    msg = %{
      "actor_type" => rec["source_actor_type"],
      "role_label" => rec["source_role_label"],
      "participant_id" => rec["source_participant_id"],
      "content" => text,
      "metadata" => rec["message_metadata"] || %{}
    }

    projectable_card_message?(msg, primary_pid)
  end

  # -- Thread rollup ---------------------------------------------------------

  @doc """
  The provider thread a Task answers, from its server-written
  `task_reply_source`, or nil. Slack: connect, channel and thread. Feishu and
  Lark: connect, chat and thread, else the root or source message.
  """
  def reply_thread(%{"source_refs" => %{"task_reply_source" => %{} = source}}) do
    connect = str(source["connect_id"])

    case str(source["provider"]) do
      "slack" ->
        thread_key("slack", connect, source["channel"], source["thread_ts"])

      provider when provider in ["feishu", "lark"] ->
        thread =
          Enum.find(
            [source["thread_id"], source["root_message_id"], source["message_id"]],
            &(str(&1) != "")
          )

        thread_key(provider, connect, source["chat_id"], thread)

      _other ->
        nil
    end
  end

  def reply_thread(_conversation), do: nil

  defp thread_key(provider, connect, place, thread) do
    if connect != "" and str(place) != "" and str(thread) != "",
      do: {provider, connect, str(place), str(thread)},
      else: nil
  end

  @doc """
  The card Participant a new card of `conversation` joins, or `:none`.

  Candidates are the active Tasks of the same Router that answer the same
  thread (`reply_thread/1`), oldest first. The first candidate with a card for
  this address (`card?`) is the anchor, or the anchor that card joined. When
  no candidate has a card yet, the oldest candidate older than
  `conversation` is the anchor and `ensure` creates its card: its own
  publication may still be running. A quarantined, legacy or full anchor card
  is not joined.
  """
  def rollup_anchor(conversation, card?, ensure)
      when is_function(card?, 1) and is_function(ensure, 1) do
    group_id = conversation["agent_group_id"]

    with {provider, _connect, _place, _thread} = thread <- reply_thread(conversation),
         [_ | _] = candidates <- thread_tasks(conversation, thread),
         {:ok, participant} <- anchor_card(group_id, conversation, candidates, card?, ensure),
         {:ok, participant} <- follow_anchor(group_id, participant),
         true <- participant["provider"] == provider and joinable?(participant),
         true <- participant["conversation_id"] != conversation["conversation_id"] do
      {:ok,
       %{
         "conversation_id" => participant["conversation_id"],
         "participant_id" => participant["participant_id"]
       }}
    else
      _none -> :none
    end
  end

  defp thread_tasks(conversation, thread) do
    case SalixIM.TaskActivityProjection.list(
           conversation["agent_group_id"],
           @rollup_candidate_limit
         ) do
      {:ok, %{"data" => tasks}} ->
        tasks
        |> Enum.filter(
          &(&1["conversation_id"] != conversation["conversation_id"] and
              is_binary(&1["created_by_agent_id"]) and
              &1["created_by_agent_id"] == conversation["created_by_agent_id"] and
              reply_thread(&1) == thread)
        )
        |> Enum.sort_by(&creation_order/1)
        |> Enum.take(@rollup_render_limit)

      _unavailable ->
        []
    end
  end

  defp creation_order(conversation),
    do: {int_or(conversation["created_at"], 0), str(conversation["conversation_id"])}

  defp anchor_card(group_id, conversation, [oldest | _] = candidates, card?, ensure) do
    Enum.find_value(candidates, fn candidate ->
      case card_participants(group_id, candidate["conversation_id"], card?) do
        [participant | _] -> {:ok, participant}
        [] -> nil
      end
    end) ||
      if creation_order(oldest) < creation_order(conversation) do
        with {:ok, participant} <- ensure.(oldest),
             do: {:ok, Map.put(participant, "conversation_id", oldest["conversation_id"])}
      else
        :none
      end
  end

  # A Task Conversation holds a router, its workers and a few provider
  # surfaces: one participant page bounds this read.
  defp card_participants(group_id, conversation_id, card?) do
    case Conversations.list_group_conversation_participants(group_id, conversation_id,
           limit: @rollup_participant_page
         ) do
      {:ok, %{"participants" => participants}} ->
        Enum.filter(participants, &(participant?(&1) and card?.(&1)))

      _unavailable ->
        []
    end
  end

  # The anchor card may itself be a member of an older card: join that one.
  # A member never names a member, so one hop is enough.
  defp follow_anchor(group_id, participant) do
    case get_in(participant, ["payload", "rollup_anchor"]) do
      %{"conversation_id" => conversation_id, "participant_id" => participant_id} ->
        with {:ok, anchor} <-
               Conversations.get_group_conversation_participant(
                 group_id,
                 conversation_id,
                 participant_id
               ),
             nil <- get_in(anchor, ["payload", "rollup_anchor"]) do
          {:ok, anchor}
        else
          _ -> :none
        end

      _anchor ->
        {:ok, participant}
    end
  end

  defp joinable?(%{"payload" => payload} = participant) do
    participant?(participant) and payload["projection_version"] == @projection_version and
      str(payload["blocked_reason"]) == "" and
      length(List.wrap(payload["rollup_rows"])) < @rollup_member_limit
  end

  defp joinable?(_participant), do: false

  @doc "Marks new card attrs as a member of `anchor` (see `rollup_anchor/3`)."
  def join_rollup(attrs, anchor),
    do: put_in(attrs, ["payload", "rollup_anchor"], anchor)

  @doc "True for a member card, which forwards its row instead of writing."
  def rollup_member?(%{"rollup_anchor" => %{"conversation_id" => _, "participant_id" => _}}),
    do: true

  def rollup_member?(_payload), do: false

  @doc """
  Forwards a member's current row to its anchor card. The idempotency key is
  the member delivery, so a replay appends nothing new. A row that did not
  change since the last forward is not sent again.
  """
  def forward_rollup(rec, desired) do
    row = rollup_row(desired, rec["conversation_id"])
    anchor = desired["rollup_anchor"]
    delivery = str(rec["delivery_id"] || rec["operation_ref"] || rec["message_id"])

    cond do
      row == desired["rollup_row"] ->
        {:ok, rollup_receipt(desired, row)}

      delivery == "" ->
        {:error, :task_card_rollup_delivery_unidentified}

      true ->
        case ConversationServer.send_provider_participant_message(
               rec["agent_group_id"],
               anchor["conversation_id"],
               anchor["participant_id"],
               %{
                 "idempotency_key" =>
                   "task-card-rollup:" <> str(rec["conversation_id"]) <> ":" <> delivery,
                 "content" => "Task card rollup row",
                 "metadata" => %{"task_card_rollup_row" => row}
               }
             ) do
          {:ok, _queued} -> {:ok, rollup_receipt(desired, row)}
          {:error, _reason} = error -> error
        end
    end
  end

  defp rollup_receipt(desired, row),
    do: %{"participant_receipt" => %{"payload" => Map.put(desired, "rollup_row", row)}}

  @doc "One compact row of a Task card projection."
  def rollup_row(payload, conversation_id) do
    %{
      "conversation_id" => str(conversation_id),
      "title" => title(payload["title"]),
      "lifecycle" => lifecycle(payload["lifecycle"], "active"),
      "summary" => rollup_summary(payload)
    }
  end

  defp rollup_summary(payload) do
    text =
      case output(payload) do
        "" -> str(payload["output"])
        latest -> latest
      end

    case Regex.run(@pull_request_url, text) do
      [url | _] ->
        url

      nil ->
        text
        |> String.split("\n")
        |> Enum.map(&String.trim/1)
        |> Enum.find("", &(&1 != ""))
        |> one_line()
    end
  end

  defp one_line(text) do
    if String.length(text) > @rollup_summary_chars,
      do: String.slice(text, 0, @rollup_summary_chars - 1) <> "…",
      else: text
  end

  defp advance_rollup(payload, %{"conversation_id" => id} = row)
       when is_binary(id) and id != "" do
    row = %{
      "conversation_id" => id,
      "title" => title(row["title"]),
      "lifecycle" => lifecycle(row["lifecycle"], "active"),
      "summary" => row["summary"] |> str() |> one_line()
    }

    rows = List.wrap(payload["rollup_rows"])

    rows =
      cond do
        Enum.any?(rows, &(&1["conversation_id"] == id)) ->
          Enum.map(rows, &if(&1["conversation_id"] == id, do: row, else: &1))

        length(rows) < @rollup_member_limit ->
          rows ++ [row]

        true ->
          rows
      end

    Map.put(payload, "rollup_rows", rows)
  end

  defp advance_rollup(payload, _row), do: payload

  @doc "True when the card shows the rows of more than one Task."
  def rollup?(%{"rollup_rows" => [_ | _]}), do: true
  def rollup?(_payload), do: false

  @doc """
  The rollup card: title, aggregate status, the shown rows (the anchor
  first) and the number of rows not shown.
  """
  def rollup(payload, anchor_conversation_id) do
    rows = [rollup_row(payload, anchor_conversation_id) | List.wrap(payload["rollup_rows"])]
    total = length(rows)
    statuses = Enum.map(rows, &elem(status(&1["lifecycle"]), 0))
    done = Enum.count(statuses, &(&1 == "complete"))

    status =
      cond do
        "in_progress" in statuses -> "in_progress"
        "error" in statuses -> "error"
        true -> "complete"
      end

    %{
      "title" => "#{total} parallel tasks (#{done}/#{total} done)",
      "status" => status,
      "rows" => Enum.take(rows, @rollup_render_limit),
      "hidden" => max(total - @rollup_render_limit, 0)
    }
  end

  @doc "The rollup rows as a compact Markdown list."
  def rollup_lines(%{"rows" => rows, "hidden" => hidden}) do
    lines =
      Enum.map(rows, fn row ->
        {_status, label} = status(row["lifecycle"])

        case row["summary"] do
          "" -> "- **#{label}** · #{row["title"]}"
          summary -> "- **#{label}** · #{row["title"]} — #{summary}"
        end
      end)

    lines = if hidden > 0, do: lines ++ ["- +#{hidden} more"], else: lines
    Enum.join(lines, "\n")
  end

  defp nonempty_audience?(nil), do: true
  defp nonempty_audience?(%{"participant_ids" => [_ | _]}), do: true
  defp nonempty_audience?(_audience), do: false
end
