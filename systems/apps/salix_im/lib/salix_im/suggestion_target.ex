defmodule SalixIM.SuggestionTarget do
  @moduledoc """
  Read-only authority for a Conversation's current follow-up suggestion target.

  Scans the projected tail outside the `ConversationActor` mailbox, returning
  both the authoritative target and the snapshot-consistent message window
  capped at `target_seq` so callers never assemble model context from a later
  tail read.

  Every tail message is classified into one of three buckets (control checks run
  before skips; everything unknown fails closed as `:barrier`):

  - `:skip` — bookkeeping provider app events (`SalixIM.ReplyPreview.bookkeeping_app_event?/1`),
    pure `[[comma-context]]` notes with no control metadata, and standalone
    `milestone`-only Agent messages.
  - `:candidate` — a normal human-facing Agent reply (`kind` nil/`"message"`, no
    control `metadata.message_type`, `metadata.kind` either nil or an allowed
    Worker reply kind such as `"station_task"` / `"mini_app_deploy"`, only
    standard reply content block types, no `question` block, non-empty text).
  - `:barrier` — everything else: user messages (text or media-only), inbound
    and outbound `platform_message` entries, notices, hidden task watch/control
    messages, Task briefs, open question cards, Router-to-Worker instructions,
    and unknown metadata/block/kind types.

  For an eligible candidate, checks bounded Session activity for the
  Conversation's own Router (for `user_chat`, covering both Home and Linear) or
  bounded Task roster (Router plus up to 6 active Worker slots for `agent_task`).
  Active work (including running a tool call) returns `:deferred`; structured
  `wait_for` (`waiting: true`) and stopped/missing sessions count as idle
  (`:ready`). Station-hosted sandbox Workers do not publish `SessionActivity`,
  so their in-flight state is gated locally by clients and by Router addressing.
  """

  alias SalixIM.{
    ConversationMessage,
    ConversationMilestone,
    ConversationParticipantActivity,
    ConversationParticipantPGStore,
    ConversationQuestion,
    Conversations,
    ReplyPreview,
    TaskSessionSlots,
    TaskStatus
  }

  @tail_page_limit 50
  @max_skip_pages 4
  @max_task_worker_sessions 6
  @activity_read_concurrency 8
  @activity_read_timeout_ms 2_500
  @context_marker "[[comma-context]]"

  @allowed_reply_metadata_kinds MapSet.new([
                                  "station_task",
                                  "mini_app_deploy"
                                ])

  @allowed_reply_block_types MapSet.new([
                               "text",
                               "milestone",
                               "conversation_ref",
                               "file",
                               "image",
                               "image_url",
                               "local_file",
                               "dynamic_ui",
                               "mini_app"
                             ])

  @idle_activity_errors [
    :session_id_missing,
    :session_not_found,
    :participant_status_unavailable,
    :agent_id_missing
  ]

  @type target_result :: %{
          status: :ready | :deferred,
          target_message_id: String.t() | nil,
          target_seq: pos_integer() | nil,
          messages: [map()],
          first_seq: pos_integer() | nil,
          has_older: boolean()
        }

  @spec resolve(String.t(), String.t(), keyword()) :: {:ok, target_result()} | {:error, term()}
  def resolve(group_id, conversation_id, opts \\ []) do
    with {:ok, conversation} <- Conversations.get_group_conversation(group_id, conversation_id) do
      if conversation["kind"] in ["user_chat", "agent_task"] do
        resolve_conversation(group_id, conversation_id, conversation, opts)
      else
        {:ok, empty_ready(nil)}
      end
    end
  end

  @doc false
  @spec classify_message(map(), map()) :: :skip | :candidate | :barrier
  def classify_message(%{} = message, %{} = conversation) do
    cond do
      ReplyPreview.bookkeeping_app_event?(message) ->
        :skip

      barrier_metadata_or_envelope?(message, conversation) ->
        :barrier

      skip_message?(message) ->
        :skip

      candidate_message?(message) ->
        :candidate

      true ->
        :barrier
    end
  end

  def classify_message(_message, _conversation), do: :barrier

  defp resolve_conversation(group_id, conversation_id, conversation, opts) do
    with {:ok, tail_outcome} <-
           scan_tail(group_id, conversation_id, conversation, nil, [], @max_skip_pages) do
      case tail_outcome do
        :none ->
          {:ok, empty_ready(nil)}

        {:candidate, candidate, window} ->
          evaluate_candidate(group_id, conversation_id, conversation, candidate, window, opts)
      end
    end
  end

  defp scan_tail(_group_id, _conversation_id, _conversation, _before_seq, _acc, 0),
    do: {:ok, :none}

  defp scan_tail(group_id, conversation_id, conversation, before_seq, acc, pages_left) do
    page_opts =
      [limit: @tail_page_limit, reply_previews: false]
      |> maybe_put_before(before_seq)

    with {:ok, page} <-
           Conversations.list_group_conversation_message_page(
             group_id,
             conversation_id,
             page_opts
           ) do
      page_messages = page["messages"] || []
      combined = page_messages ++ acc
      first_seq = get_in(page, ["covered", "first_seq"])
      has_older = page["has_older"] == true

      case find_tail_outcome(page_messages, conversation) do
        :all_skipped ->
          if has_older and is_integer(first_seq) and first_seq > 1 and
               (is_nil(before_seq) or first_seq < before_seq) do
            scan_tail(
              group_id,
              conversation_id,
              conversation,
              first_seq,
              combined,
              pages_left - 1
            )
          else
            {:ok, :none}
          end

        :none ->
          {:ok, :none}

        {:candidate, candidate} ->
          window = %{
            messages: trim_through_candidate(combined, candidate),
            first_seq: first_seq,
            has_older: has_older
          }

          {:ok, {:candidate, candidate, window}}
      end
    end
  end

  defp find_tail_outcome(messages, conversation) do
    messages
    |> Enum.reverse()
    |> Enum.reduce_while(:all_skipped, fn message, _acc ->
      case classify_message(message, conversation) do
        :skip -> {:cont, :all_skipped}
        :candidate -> {:halt, {:candidate, message}}
        :barrier -> {:halt, :none}
      end
    end)
  end

  defp trim_through_candidate(messages, %{"seq" => seq}) when is_integer(seq) do
    Enum.filter(messages, fn
      %{"seq" => msg_seq} when is_integer(msg_seq) -> msg_seq <= seq
      _other -> true
    end)
  end

  defp trim_through_candidate(messages, %{"message_id" => id}) when is_binary(id) do
    case Enum.find_index(messages, &(&1["message_id"] == id)) do
      nil -> messages
      index -> Enum.take(messages, index + 1)
    end
  end

  defp trim_through_candidate(messages, _candidate), do: messages

  defp evaluate_candidate(group_id, conversation_id, conversation, candidate, window, opts) do
    candidate_id = candidate["message_id"]
    requested_id = normalize_optional_id(opts[:message_id])

    case check_task_router_audience(group_id, conversation_id, conversation, candidate, opts) do
      :blocked ->
        {:ok, empty_ready(nil)}

      :deferred ->
        if is_binary(requested_id) and requested_id != candidate_id do
          {:ok, empty_ready(nil)}
        else
          {:ok, empty_deferred(candidate_id)}
        end

      :allowed ->
        if is_binary(requested_id) and requested_id != candidate_id do
          {:ok, empty_ready(candidate_id)}
        else
          check_relevant_activity(
            group_id,
            conversation_id,
            conversation,
            candidate,
            window,
            opts
          )
        end
    end
  end

  defp check_task_router_audience(
         group_id,
         conversation_id,
         %{"kind" => "agent_task"} = conversation,
         candidate,
         opts
       ) do
    router_agent_id = router_agent_id(conversation, opts)

    if router_message?(candidate, router_agent_id) do
      evaluate_router_audience(group_id, conversation_id, conversation, candidate)
    else
      :allowed
    end
  end

  defp check_task_router_audience(_group_id, _conversation_id, _conversation, _candidate, _opts),
    do: :allowed

  defp evaluate_router_audience(group_id, conversation_id, conversation, candidate) do
    case explicit_audience_ids(candidate) do
      :none ->
        if TaskStatus.terminal?(conversation["status"]), do: :allowed, else: :blocked

      {:explicit, effective_ids} ->
        check_explicit_recipients(group_id, conversation_id, effective_ids)
    end
  end

  defp explicit_audience_ids(message) do
    filter_ids = participant_id_list(message["delivery_filter"])
    mention_ids = participant_id_list(message["mentions"])

    case {filter_ids, mention_ids} do
      {nil, nil} ->
        :none

      _explicit ->
        effective =
          ((filter_ids || []) ++ (mention_ids || []))
          |> Enum.uniq()
          |> Enum.filter(&(is_binary(&1) and ConversationMessage.addressed_to?(&1, message)))

        {:explicit, effective}
    end
  end

  defp check_explicit_recipients(_group_id, _conversation_id, []), do: :allowed

  defp check_explicit_recipients(group_id, conversation_id, participant_ids) do
    Enum.reduce_while(participant_ids, :allowed, fn participant_id, _acc ->
      scope = ConversationParticipantPGStore.new(group_id, conversation_id, participant_id)

      case ConversationParticipantPGStore.read(scope) do
        {:ok, %{"actor_type" => "agent"}, _revision} ->
          {:halt, :blocked}

        {:ok, _non_agent, _revision} ->
          {:cont, :allowed}

        {:error, :not_found} ->
          {:halt, :blocked}

        {:error, _transient} ->
          {:halt, :deferred}
      end
    end)
  end

  defp check_relevant_activity(group_id, conversation_id, conversation, candidate, window, opts) do
    candidate_id = candidate["message_id"]

    case load_activity_participants(group_id, conversation_id, conversation, opts) do
      {:ok, []} ->
        {:ok, ready_window(candidate, window)}

      {:ok, participants} ->
        case read_agent_activity_state(group_id, conversation_id, participants, opts) do
          :idle -> {:ok, ready_window(candidate, window)}
          :busy -> {:ok, empty_deferred(candidate_id)}
        end

      {:error, _unavailable} ->
        {:ok, empty_deferred(candidate_id)}
    end
  end

  defp load_activity_participants(
         group_id,
         conversation_id,
         %{"kind" => "agent_task"} = conversation,
         opts
       ) do
    router_id = router_agent_id(conversation, opts)
    worker_id = normalize_optional_id(conversation["task_worker_agent_id"])
    ids = Enum.uniq(Enum.reject([router_id, worker_id], &is_nil/1))

    with {:ok, rows} <-
           load_roster_rows(group_id, conversation_id, ids, @max_task_worker_sessions + 4) do
      router =
        if is_binary(router_id) do
          Enum.find(rows, fn p ->
            p["agent_id"] == router_id and
              p["role_label"] in [nil, "router", "delegator", "agent"]
          end)
        end

      workers =
        rows
        |> Enum.filter(fn p ->
          p["role_label"] == "worker" and
            (is_nil(worker_id) or p["agent_id"] == worker_id)
        end)
        |> Enum.sort_by(fn p ->
          {if(TaskSessionSlots.primary_worker?(p), do: 0, else: 1),
           TaskSessionSlots.normalize_target_key(p["target_key"]) || "", p["participant_id"]}
        end)
        |> Enum.take(@max_task_worker_sessions)

      participants =
        [router | workers] |> Enum.reject(&is_nil/1) |> Enum.uniq_by(& &1["participant_id"])

      {:ok, participants}
    end
  end

  defp load_activity_participants(
         group_id,
         conversation_id,
         %{"kind" => "user_chat"} = conversation,
         opts
       ) do
    case router_agent_id(conversation, opts) do
      router_id when is_binary(router_id) ->
        with {:ok, rows} <-
               ConversationParticipantPGStore.active_agents_by_ids(
                 group_id,
                 conversation_id,
                 [router_id],
                 2
               ) do
          {:ok, Enum.take(rows, 1)}
        end

      nil ->
        with {:ok, rows} <-
               ConversationParticipantPGStore.active_agents(group_id, conversation_id, 2) do
          {:ok, Enum.take(rows, 1)}
        end
    end
  end

  defp load_roster_rows(group_id, conversation_id, [], limit),
    do: ConversationParticipantPGStore.active_agents(group_id, conversation_id, limit)

  defp load_roster_rows(group_id, conversation_id, ids, limit),
    do: ConversationParticipantPGStore.active_agents_by_ids(group_id, conversation_id, ids, limit)

  defp read_agent_activity_state(group_id, conversation_id, agents, opts) do
    timeout_ms = Keyword.get(opts, :activity_timeout_ms, @activity_read_timeout_ms)

    agents
    |> SystemsClock.async_stream(
      fn participant ->
        ConversationParticipantActivity.read(
          group_id,
          conversation_id,
          participant["participant_id"],
          participant
        )
      end,
      ordered: false,
      max_concurrency: @activity_read_concurrency,
      timeout: timeout_ms,
      on_timeout: :kill_task
    )
    |> Enum.reduce(:idle, fn
      {:ok, {:ok, status}}, acc ->
        if busy_activity?(status), do: :busy, else: acc

      {:ok, {:error, reason}}, acc when reason in @idle_activity_errors ->
        acc

      {:ok, {:error, _unavailable}}, _acc ->
        :busy

      {:exit, _reason}, _acc ->
        :busy
    end)
  end

  defp busy_activity?(%{"activity" => %{"state" => "active", "waiting" => true}}), do: false
  defp busy_activity?(%{"activity" => %{"state" => "active"}}), do: true
  defp busy_activity?(_status), do: false

  # ---- 3-bucket tail classification (control-first, positive allowlists) ----

  defp barrier_metadata_or_envelope?(message, conversation) do
    metadata = message["metadata"] || %{}
    conversation_id = conversation["conversation_id"]

    is_map(message["platform_message"]) or
      message["kind"] not in [nil, "message"] or
      is_map(message["agent_input"]) or
      proactive_side_message?(message) or
      not is_nil(metadata["message_type"]) or
      barrier_metadata_kind?(metadata["kind"]) or
      metadata["task_request"] == true or
      (is_binary(conversation_id) and
         message["client_request_id"] == "delegate-task-" <> conversation_id)
  end

  defp barrier_metadata_kind?(nil), do: false

  defp barrier_metadata_kind?(kind) when is_binary(kind),
    do: not MapSet.member?(@allowed_reply_metadata_kinds, kind)

  defp barrier_metadata_kind?(_other), do: true

  defp skip_message?(message) do
    pure_comma_context?(message["content"]) or standalone_milestone?(message)
  end

  defp pure_comma_context?(content) do
    not has_non_text_block?(content) and
      content
      |> raw_text()
      |> String.trim_leading()
      |> String.starts_with?(@context_marker)
  end

  defp standalone_milestone?(%{"actor_type" => "agent", "content" => blocks}) do
    ConversationMilestone.only_milestones?(blocks)
  end

  defp standalone_milestone?(_message), do: false

  defp candidate_message?(message) do
    content = message["content"]

    is_binary(message["message_id"]) and message["message_id"] != "" and
      message["actor_type"] == "agent" and
      ConversationQuestion.question_block(content) == nil and
      normal_reply_content?(content)
  end

  defp normal_reply_content?(text) when is_binary(text), do: String.trim(text) != ""

  defp normal_reply_content?(blocks) when is_list(blocks) and blocks != [] do
    Enum.all?(blocks, fn
      %{"type" => type} when is_binary(type) -> MapSet.member?(@allowed_reply_block_types, type)
      _other -> false
    end) and String.trim(raw_text(blocks)) != ""
  end

  defp normal_reply_content?(_content), do: false

  defp proactive_side_message?(%{"metadata" => %{} = meta}) do
    meta["proactive_automatic"] == true or
      is_map(meta["station_task_question"]) or
      is_map(meta["synced_to_stillfail"]) or
      is_binary(meta["mail_source"])
  end

  defp proactive_side_message?(_message), do: false

  defp router_agent_id(conversation, opts) do
    normalize_optional_id(conversation["created_by_agent_id"]) ||
      normalize_optional_id(opts[:router_agent_id])
  end

  defp router_message?(message, router_agent_id) do
    message["role_label"] in ["router", "delegator"] or
      (is_binary(router_agent_id) and message["agent_id"] == router_agent_id)
  end

  defp participant_id_list(%{"participant_ids" => ids}) when is_list(ids), do: ids
  defp participant_id_list(_value), do: nil

  defp has_non_text_block?(blocks) when is_list(blocks) do
    Enum.any?(blocks, fn
      %{"type" => "text"} -> false
      _other -> true
    end)
  end

  defp has_non_text_block?(_content), do: false

  defp raw_text(text) when is_binary(text), do: text

  defp raw_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      _other -> []
    end)
    |> Enum.join("\n")
  end

  defp raw_text(_content), do: ""

  defp maybe_put_before(opts, before_seq) when is_integer(before_seq),
    do: Keyword.put(opts, :before, before_seq)

  defp maybe_put_before(opts, _before_seq), do: opts

  defp normalize_optional_id(id) when is_binary(id) do
    case String.trim(id) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_id(_other), do: nil

  defp ready_window(candidate, window) do
    %{
      status: :ready,
      target_message_id: candidate["message_id"],
      target_seq: candidate["seq"],
      messages: window.messages,
      first_seq: window.first_seq,
      has_older: window.has_older
    }
  end

  defp empty_ready(target_message_id) do
    %{
      status: :ready,
      target_message_id: target_message_id,
      target_seq: nil,
      messages: [],
      first_seq: nil,
      has_older: false
    }
  end

  defp empty_deferred(target_message_id) do
    %{
      status: :deferred,
      target_message_id: target_message_id,
      target_seq: nil,
      messages: [],
      first_seq: nil,
      has_older: false
    }
  end
end
