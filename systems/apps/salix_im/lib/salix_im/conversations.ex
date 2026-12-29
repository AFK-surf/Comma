defmodule SalixIM.Conversations do
  @moduledoc """
  Bounded, read-only projections of durable conversation state.

  Reads never start an owner, repair an index, or mutate conversation storage.
  All production mutations enter through `SalixIM.ConversationServer`.
  """

  alias SalixIM.{
    ConversationArchive,
    ConversationGroupActor,
    ConversationMessage,
    ConversationPGStore,
    ConversationParticipantPGStore,
    ConversationParticipantActivity,
    ConversationQuestion,
    GroupDirectory
  }

  alias SalixIM.Ports.AgentDelivery
  alias SalixStore.{CasRecord, ConversationSearch, Ids, Keys, SearchDocumentEnvelope}

  @default_limit 200
  @max_limit 1_000
  @message_page_default_limit 100
  @message_page_max_limit 200
  @participant_limit SalixIM.ConversationLimits.participant_limit()
  @participant_page_limit SalixIM.ConversationLimits.participant_page_limit()
  @pin_limit 200
  @search_conversation_limit 200
  @search_message_limit 200
  @participant_status_read_concurrency 8
  @participant_status_read_timeout 2_500
  @final_message_scan_page_size 16
  @internal_conversation_fields [
    "messages",
    "participants",
    "last_label_proposal_id",
    "last_final_message_id",
    "last_final_message_seq",
    "task_public_output_message_id",
    "_task_feed_cluster",
    "_participant_identity_slots",
    "log_start_seq",
    "_list_index_previous_updated_at",
    "dynamic_title"
  ]
  @visibility_filter_max_batches 8

  @spec list_group_conversations(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_group_conversations(group_id, opts \\ []) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id),
         {:ok, cursor} <- decode_conversation_cursor(opts[:cursor]),
         {:ok, limit} <- strict_limit(opts[:limit]),
         {:ok, kind} <- strict_conversation_kind(opts[:kind]),
         {:ok, archive} <- strict_archive_filter(opts[:archive]),
         {:ok, statuses} <- strict_status_filters(opts[:status], opts[:statuses]),
         {:ok, exclude_parent_reported?} <-
           strict_boolean_opt(
             opts[:exclude_parent_reported_children],
             "exclude_parent_reported_children"
           ),
         {:ok, exclude_quick_cua?} <-
           strict_boolean_opt(opts[:exclude_quick_cua], "exclude_quick_cua"),
         {:ok, data, has_more, next_cursor} <-
           list_group_conversation_page(
             group_id,
             cursor,
             limit,
             kind,
             opts[:active_since],
             archive,
             statuses,
             exclude_parent_reported?,
             exclude_quick_cua?
           ) do
      {:ok,
       %{"data" => Enum.map(data, &project_conversation/1), "has_more" => has_more}
       |> put_optional("next_cursor", next_cursor)}
    end
  end

  # Group triage Tasks stay private. Apply optional filters before pagination
  # so hidden Tasks do not use up the requested page size.
  defp list_group_conversation_page(
         group_id,
         cursor,
         limit,
         kind,
         active_since,
         archive,
         statuses,
         exclude_parent_reported?,
         exclude_quick_cua?
       ) do
    hidden? = fn task ->
      group_triage_task?(task) or
        (exclude_parent_reported? and SalixIM.ChildTaskReport.reports_to_parent?(task)) or
        (exclude_quick_cua? and quick_cua_task?(task))
    end

    list_visible_conversation_batches(
      group_id,
      cursor,
      limit,
      kind,
      active_since,
      archive,
      statuses,
      hidden?,
      [],
      @visibility_filter_max_batches
    )
  end

  defp list_visible_conversation_batches(
         group_id,
         cursor,
         limit,
         kind,
         active_since,
         archive,
         statuses,
         hidden?,
         acc,
         batches_left
       ) do
    remaining = max(limit - length(acc), 0)
    batch_limit = min(max(remaining + 1, 20), @max_limit + 1)

    with {:ok, rows} <-
           list_conversation_records(
             group_id,
             cursor,
             batch_limit,
             kind,
             active_since,
             archive,
             statuses
           ) do
      visible = Enum.reject(rows, hidden?)
      next_acc = acc ++ visible
      exhausted? = length(rows) < batch_limit

      cond do
        length(next_acc) > limit ->
          {data, _rest} = Enum.split(next_acc, limit)
          {:ok, data, true, encode_conversation_cursor(List.last(data))}

        exhausted? ->
          {:ok, next_acc, false, nil}

        batches_left <= 1 ->
          {:ok, next_acc, true, encode_conversation_cursor(List.last(rows))}

        true ->
          last_row = List.last(rows)

          next_cursor =
            {SalixIM.TaskArchive.list_timestamp(last_row), last_row["conversation_id"] || ""}

          list_visible_conversation_batches(
            group_id,
            next_cursor,
            limit,
            kind,
            active_since,
            archive,
            statuses,
            hidden?,
            next_acc,
            batches_left - 1
          )
      end
    end
  end

  @doc """
  Lists Conversations across multiple Groups in a single keyset-paginated query,
  ordered by `(list_timestamp DESC, conversation_id ASC)` to match
  `list_group_conversations/2`. Each projected item includes `"group_id"`.
  """
  @spec list_groups_conversations([String.t()], keyword()) :: {:ok, map()} | {:error, term()}
  def list_groups_conversations(group_ids, opts \\ []) when is_list(group_ids) do
    valid_group_ids =
      group_ids
      |> Enum.filter(&Ids.valid_group_id?/1)
      |> Enum.uniq()

    if valid_group_ids == [] do
      {:ok, %{"data" => [], "has_more" => false}}
    else
      with {:ok, cursor} <- decode_conversation_cursor(opts[:cursor]),
           {:ok, limit} <- strict_limit(opts[:limit]),
           {:ok, kind} <- strict_conversation_kind(opts[:kind]),
           {:ok, archive} <- strict_archive_filter(opts[:archive]),
           {:ok, statuses} <- strict_status_filters(opts[:status], opts[:statuses]),
           {:ok, records} <-
             list_multi_group_conversation_records(
               valid_group_ids,
               cursor,
               limit + 1,
               kind,
               opts[:active_since],
               archive,
               statuses,
               opts[:conversation_ids]
             ) do
        {data, rest} = Enum.split(records, limit)

        {:ok,
         %{
           # The cursor follows the page read; a group triage investigation's
           # Task is left out of it (`SalixIM.GroupTriageTask`).
           "data" =>
             data
             |> Enum.reject(&group_triage_task?/1)
             |> Enum.map(fn conv ->
               conv
               |> project_conversation()
               |> Map.put("group_id", conv["agent_group_id"])
             end),
           "has_more" => rest != []
         }
         |> put_optional(
           "next_cursor",
           if(rest != [], do: encode_conversation_cursor(List.last(data)))
         )}
      end
    end
  end

  def list_group_activity_tasks(group_id) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id),
         {:ok, %{"data" => data}} <-
           SalixIM.TaskActivityProjection.list(group_id, 2, exclude_recurring: true) do
      {:ok, %{"data" => Enum.map(data, &project_conversation/1)}}
    end
  end

  @spec get_group_conversation(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_group_conversation(group_id, conversation_id) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id),
         {:ok, conversation} <- get_group_conversation_record(group_id, conversation_id) do
      {:ok, project_conversation(conversation)}
    end
  end

  @doc false
  @spec get_group_conversation_records(String.t(), [String.t()]) ::
          {:ok, %{optional(String.t()) => map()}} | {:error, term()}
  def get_group_conversation_records(group_id, conversation_ids)
      when is_binary(group_id) and is_list(conversation_ids) do
    cond do
      not Ids.valid_group_id?(group_id) ->
        {:error, {:bad_request, "invalid group_id"}}

      conversation_ids == [] ->
        with {:ok, _group} <- GroupDirectory.get_group(group_id), do: {:ok, %{}}

      not Enum.all?(conversation_ids, &Ids.valid_conversation_id?/1) ->
        {:error, {:bad_request, "invalid conversation_id"}}

      true ->
        with {:ok, _group} <- GroupDirectory.get_group(group_id) do
          conversation_ids
          |> Enum.uniq()
          |> Enum.chunk_every(200)
          |> Enum.reduce_while({:ok, %{}}, fn batch, {:ok, acc} ->
            case ConversationPGStore.read_many(group_id, batch) do
              {:ok, %{} = found} -> {:cont, {:ok, Map.merge(acc, found)}}
              {:error, _reason} = error -> {:halt, error}
            end
          end)
        end
    end
  end

  @doc false
  @spec get_group_conversation_record(String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def get_group_conversation_record(group_id, conversation_id) do
    cond do
      not Ids.valid_group_id?(group_id) ->
        {:error, {:bad_request, "invalid group_id"}}

      not Ids.valid_conversation_id?(conversation_id) ->
        {:error, {:bad_request, "invalid conversation_id"}}

      true ->
        case ConversationPGStore.read(ConversationPGStore.new(group_id, conversation_id)) do
          {:ok, %{"deleted_at" => deleted_at}, _revision} when not is_nil(deleted_at) ->
            {:error, :not_found}

          {:ok, conversation, _revision} ->
            {:ok, conversation}

          other ->
            other
        end
    end
  end

  def get_group_conversation_with_messages(group_id, conversation_id, opts \\ []) do
    with {:ok, conversation} <- get_group_conversation_record(group_id, conversation_id),
         projected = project_conversation(conversation),
         {:ok, messages} <- list_messages(conversation, opts),
         presented = present_for_transcript(conversation, messages, opts),
         {:ok, final_id} <- resolve_final_message_id(conversation, presented, opts),
         {:ok, question_answers} <-
           maybe_question_deciders_for_main_scope(conversation, messages, opts) do
      result = %{
        "conversation" => projected,
        "messages" => presented,
        "final_message_id" => final_id
      }

      result =
        if conversation["kind"] == "user_chat" and opts[:scope] in ["main", "all"] do
          ready? = main_scope_ready?(conversation)

          result
          |> Map.put("threads_indexed", ready?)
          |> Map.put(
            "applied_scope",
            if(opts[:scope] == "main" and ready?, do: "main", else: "all")
          )
        else
          result
        end

      {:ok, maybe_put_question_answers(result, question_answers)}
    end
  end

  defp resolve_final_message_id(conversation, presented, opts) do
    case final_message_id(presented) do
      id when is_binary(id) ->
        {:ok, id}

      nil ->
        tail_seq = conversation_tail_seq(conversation)
        head_seq = conversation_head_seq(conversation)

        min_seq =
          case opts[:tail] do
            tail when is_integer(tail) and tail > 0 -> max(tail_seq - tail + 1, head_seq)
            _ -> head_seq
          end

        cond do
          Map.has_key?(conversation, "last_final_message_id") and
              Map.has_key?(conversation, "last_final_message_seq") ->
            id = conversation["last_final_message_id"]
            seq = conversation["last_final_message_seq"]

            if is_binary(id) and is_integer(seq) and seq >= min_seq,
              do: {:ok, id},
              else: {:ok, nil}

          is_integer(opts[:after_seq]) and tail_seq > 0 ->
            scan_final_message_id(conversation, min(opts[:after_seq], tail_seq), min_seq)

          true ->
            {:ok, nil}
        end
    end
  end

  defp scan_final_message_id(_conversation, cursor, min_seq) when cursor < min_seq,
    do: {:ok, nil}

  defp scan_final_message_id(conversation, cursor, min_seq) do
    first_seq = max(cursor - @final_message_scan_page_size + 1, min_seq)
    count = cursor - first_seq + 1

    with {:ok, chunk} <- collect_messages(conversation, first_seq, count) do
      case final_message_id(chunk) do
        id when is_binary(id) -> {:ok, id}
        nil -> scan_final_message_id(conversation, first_seq - 1, min_seq)
      end
    end
  end

  defp final_message_id(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{"actor_type" => actor_type, "message_id" => id}
      when actor_type in ["agent", "system"] and is_binary(id) ->
        id

      _ ->
        nil
    end)
  end

  # Messages as readers see them: provider presentation of the stored Messages.
  defp present(conversation, messages),
    do: SalixIM.PlatformMessage.project_all(conversation["agent_group_id"], messages)

  defp present_for_transcript(conversation, messages, opts) do
    conversation
    |> present(messages)
    |> SalixIM.ReplyPreview.attach(conversation, opts)
  end

  def list_group_conversation_participants(group_id, conversation_id, opts \\ []) do
    with {:ok, _conversation} <- get_group_conversation_record(group_id, conversation_id),
         {:ok, page} <- participant_page(group_id, conversation_id, opts) do
      {:ok,
       %{
         "conversation_id" => conversation_id,
         "participants" => page.data
       }
       |> put_optional("has_more", page.has_more)
       |> put_optional("next_cursor", page.next_cursor)}
    end
  end

  def get_group_conversation_participant(group_id, conversation_id, participant_id) do
    with {:ok, _conversation} <- get_group_conversation_record(group_id, conversation_id),
         :ok <- require_id(participant_id, "participant_id", &Ids.valid_participant_id?/1),
         {:ok,
          %{
            "conversation_id" => ^conversation_id,
            "participant_id" => ^participant_id
          } = participant} <-
           get_participant(group_id, conversation_id, participant_id) do
      {:ok, participant}
    else
      {:ok, _mismatched} -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  def search_group_conversations(group_id, query, opts \\ []) do
    with {:ok, q} <- search_query(query),
         {:ok, page} <-
           list_group_conversations(group_id, limit: @search_conversation_limit),
         {:ok, hits} <- search_records(searchable(page["data"]), q) do
      {:ok, hits |> Enum.sort_by(&search_sort_key/1, :desc) |> Enum.take(search_limit(opts))}
    end
  end

  @doc """
  Searches one bounded Conversation window using natural-language keyword
  overlap. Unlike `search_group_conversations/3`, the query does not need to
  appear as one contiguous phrase. At most one best hit is returned per
  Conversation.
  """
  def search_group_conversations_by_keywords(group_id, query, opts \\ []) do
    with {:ok, normalized_query} <- search_query(query),
         {:ok, terms} <- keyword_terms(normalized_query),
         {:ok, page} <-
           list_group_conversations(group_id, limit: @search_conversation_limit),
         {:ok, hits} <-
           search_records_by_keywords(searchable(page["data"]), normalized_query, terms) do
      {:ok, hits |> Enum.sort_by(&search_sort_key/1, :desc) |> Enum.take(search_limit(opts))}
    end
  end

  @doc """
  Whether `conversation` is a Task together: a Task its host shares with
  people outside the Group (`SalixIM.TaskPlacement.create_collaborative_task_conversation/4`).
  Only its people and its own Worker read what is said in it.
  """
  def collaboration_task?(%{"metadata" => %{"collaboration" => %{} = collaboration}}),
    do: map_size(collaboration) > 0

  def collaboration_task?(_conversation), do: false

  @doc """
  Whether `conversation` is the Task of one chat of a `privacy` Group
  (`SalixIM.PrivacyCftRouter`). Only that chat's own Worker reads it.
  """
  def privacy_task?(%{"metadata" => %{"privacy_cft" => %{} = chat}}), do: map_size(chat) > 0
  def privacy_task?(_conversation), do: false

  @doc """
  Whether `conversation` is the Task of a cross-Swarm ask: another Swarm's
  question that this Group answers (`SalixIM.TaskPlacement.create_cross_swarm_ask_task_conversation/4`).
  Its Router is its delegator in name only and receives nothing of it; only
  its Worker's last result leaves the Group (`SalixIM.CrossSwarmAskTask`).
  """
  def cross_swarm_ask_task?(%{"metadata" => %{"cross_swarm_ask" => %{"ask_id" => id}}})
      when is_binary(id),
      do: id != ""

  def cross_swarm_ask_task?(_conversation), do: false

  @doc """
  Whether `conversation` is the Task of one offline Dreaming run of a
  `"cxo"` Group (`SalixIM.TaskPlacement.create_cxo_dreaming_task_conversation/4`).
  Its Router is its delegator in name only and receives nothing of it: its
  Worker read the organization's Tasks, and nothing of that reaches the
  Router's Session.
  """
  def cxo_dreaming_task?(%{"metadata" => %{"cxo_dreaming" => %{"run_id" => id}}})
      when is_binary(id),
      do: id != ""

  def cxo_dreaming_task?(_conversation), do: false

  @doc """
  Whether `conversation` is the silent investigation Task of one group triage
  batch (`SalixIM.TaskPlacement.create_group_triage_task_conversation/4`).
  Its Router is its delegator in name only and receives nothing of it; only
  its Worker's last result leaves it, to the batch (`SalixIM.GroupTriageTask`).
  """
  def group_triage_task?(%{"metadata" => %{"group_triage" => %{"batch_id" => id}}})
      when is_binary(id),
      do: id != ""

  def group_triage_task?(_conversation), do: false

  def preset_reflection_task?(%{"metadata" => %{"proactive_reflection" => %{"preset" => true}}}),
    do: true

  def preset_reflection_task?(_), do: false

  @doc """
  Whether `conversation` is a legacy one-shot background proactive reflection
  Task (`BridgeForTeams.ProactiveReflection`). Retained solely for passive quiet
  settlement of in-flight historical one-shot reflection Tasks across rolling
  upgrades without nudging or waking the Router.
  """
  def proactive_reflection_task?(%{
        "metadata" => %{"proactive_reflection" => %{"preset" => true}}
      }),
      do: false

  def proactive_reflection_task?(%{"metadata" => %{"proactive_reflection" => meta}})
      when is_map(meta) and map_size(meta) > 0,
      do: true

  def proactive_reflection_task?(_conversation), do: false

  @doc """
  Whether `conversation` is a Quick Control Computer direct Worker Task
  (`SalixIM.QuickCuaTask`): created straight from a text-only QCC call without
  waking the Router, with its result and progress pushed directly back to the
  live `CallActor`. Inbox and notification lists set `exclude_quick_cua: true`
  to hide these Tasks. A step bubble can still open one by ID through `get`
  or `task_summaries`.
  """
  def quick_cua_task?(%{
        "kind" => "agent_task",
        "metadata" => %{"quick_cua_direct" => true}
      }),
      do: true

  def quick_cua_task?(_conversation), do: false

  @doc """
  Whether `conversation` is a scheduled Task with a non-empty `schedule.schedule_id`.
  """
  def scheduled_task?(%{"schedule" => %{"schedule_id" => schedule_id}})
      when is_binary(schedule_id),
      do: String.trim(schedule_id) != ""

  def scheduled_task?(_conversation), do: false

  @doc """
  Whether `conversation` is the Task the Workspace owner made by accepting
  another person's Task Request (`Comma.TaskRequests`, written only by
  `create_requested_task/3` as `metadata.task_request.id`). Its Router is its
  delegator in name only and receives nothing of it: the Task goes into review
  by itself once its Worker published a result, and that result goes back to
  the requester directly (`CommaWeb.TaskRequestReceipts`); a request from an
  organization's chat to a personal Comma keeps its draft for the owner. The
  owner's Router is never woken for it. A Task the Router made itself
  for a request (`source_refs.task_request_id` only) is not one: the Router
  chat holds its context.
  """
  def task_request_task?(%{"metadata" => %{"task_request" => %{"id" => id}}})
      when is_binary(id),
      do: id != ""

  def task_request_task?(_conversation), do: false

  # The Group's Agents search the Group's Conversations; a Task together's
  # words are its people's alone, a privacy chat's are that chat's, and a
  # cross-Swarm ask's or group triage investigation's Task reaches its Worker
  # alone.
  defp searchable(conversations),
    do:
      Enum.reject(
        conversations,
        &(collaboration_task?(&1) or privacy_task?(&1) or cross_swarm_ask_task?(&1) or
            group_triage_task?(&1))
      )

  @doc "Bounded Task-only search DTO used by the Comma public facade."
  def search_group_tasks(group_id, query, opts \\ []) do
    with {:ok, q} <- task_search_query(query),
         {:ok, search_opts} <- task_search_options(opts) do
      search_projection(group_id, q, search_opts)
    end
  end

  @doc "The Messages of one Task that match `query`, oldest first (`ConversationSearch.message_matches/3`)."
  def task_message_matches(group_id, conversation_id, query) do
    with {:ok, q} <- task_search_query(query),
         true <- Ids.valid_conversation_id?(conversation_id),
         {:ok, _group} <- GroupDirectory.get_group(group_id),
         {:ok, matches} <- ConversationSearch.message_matches(group_id, conversation_id, q) do
      {:ok, matches}
    else
      false -> {:error, {:bad_request, "invalid conversation_id"}}
      {:error, :invalid} -> {:error, {:bad_request, "invalid search parameters"}}
      {:error, :unavailable} -> {:error, :conversation_search_unavailable}
      {:error, _reason} = error -> error
    end
  end

  defp search_projection(group_id, query, search_opts) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id),
         {:ok, hits} <- ConversationSearch.search(group_id, query, search_opts) do
      {:ok, hits}
    else
      {:error, :invalid} -> {:error, {:bad_request, "invalid search parameters"}}
      {:error, :unavailable} -> {:error, :conversation_search_unavailable}
      {:error, _reason} = error -> error
    end
  end

  def list_group_conversation_messages(group_id, conversation_id, opts \\ []) do
    with {:ok, conversation} <- get_group_conversation_record(group_id, conversation_id),
         {:ok, messages} <- list_messages(conversation, opts) do
      {:ok, present(conversation, messages)}
    end
  end

  @doc false
  def message_page_max_limit, do: @message_page_max_limit

  @doc """
  One bounded, `seq`-contiguous page of Messages, positioned by a `seq` of
  this Conversation.

  At most one of `before`, `after`, or `around` selects the position; without
  one the page ends at the tail. `before` ends the page just before that
  `seq`, `after` starts it just after, and `around`
  centers it on that `seq` and fills toward the other end at the head or tail.
  A position must be a `seq` in `message_head_seq..message_tail_seq` of this
  Conversation, or the read fails with `{:error, :not_found}`. `limit` is the
  page size: default #{@message_page_default_limit}, clamped to
  #{@message_page_max_limit}.

  Internal scans can use `after_seq` as a cursor. Zero starts at the head.
  The cursor immediately before the head is valid. With `require_contiguous`,
  a missing sequence returns `{:error, {:range_gap, bounds}}`. Tombstones
  count toward the covered span and do not appear in `messages`.

  The page reports:

  - `covered`: the `seq` span it read, `nil` when it read none. A reader that
    hides a Message still knows that `seq` is read.
  - `has_older` and `has_newer`: whether the Conversation has Messages outside
    the span, at read time.
  - `bounds`: the Conversation head and tail `seq` from the same record read,
    `nil` when the Conversation has no Messages.
  """
  @spec list_group_conversation_message_page(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def list_group_conversation_message_page(group_id, conversation_id, opts \\ []) do
    with {:ok, conversation} <- get_group_conversation_record(group_id, conversation_id),
         {:ok, scope} <- message_page_scope(opts[:scope]),
         {:ok, position} <- message_page_position(opts),
         {:ok, limit} <- message_page_limit(opts[:limit]) do
      user_chat? = conversation["kind"] == "user_chat"
      scope_requested? = opts[:scope] in ["main", "all"]
      ready? = main_scope_ready?(conversation)
      main_used? = scope == "main" and ready?

      result =
        if main_used? do
          read_main_timeline_page(conversation, position, limit, opts)
        else
          read_message_page(conversation, position, limit, opts)
        end

      case result do
        {:ok, page} when user_chat? and scope_requested? ->
          {:ok,
           page
           |> Map.put("threads_indexed", ready?)
           |> Map.put("applied_scope", if(main_used?, do: "main", else: "all"))}

        other ->
          other
      end
    end
  end

  defp message_page_scope(value) when value in [nil, "", "all"], do: {:ok, "all"}
  defp message_page_scope("main"), do: {:ok, "main"}
  defp message_page_scope(_), do: {:error, {:bad_request, "scope must be main or all"}}

  defp read_main_timeline_page(conversation, position, limit, opts) do
    head_seq = conversation_head_seq(conversation)
    tail_seq = conversation_tail_seq(conversation)
    bounds = if tail_seq > 0, do: %{"head_seq" => head_seq, "tail_seq" => tail_seq}

    with :ok <- validate_indexed_position(head_seq, tail_seq, position) do
      if tail_seq == 0 do
        {:ok,
         %{
           "messages" => [],
           "covered" => nil,
           "has_older" => false,
           "has_newer" => false,
           "bounds" => nil
         }}
      else
        pg_scope =
          ConversationPGStore.new(conversation["agent_group_id"], conversation["conversation_id"])

        with {:ok, %{messages: messages, has_older: has_older, has_newer: has_newer}} <-
               ConversationPGStore.main_timeline_page(pg_scope, position, limit),
             {:ok, question_answers} <-
               load_presented_main_question_deciders(
                 conversation,
                 pg_scope,
                 messages,
                 opts[:open_question_ids]
               ) do
          covered = covered_span(messages)
          presented = present_for_transcript(conversation, messages, opts)

          {:ok,
           %{
             "messages" => presented,
             "covered" => covered,
             "has_older" => has_older,
             "has_newer" => has_newer,
             "bounds" => bounds
           }
           |> maybe_put_question_answers(question_answers)}
        end
      end
    else
      {:error, :range_gap} -> {:error, {:range_gap, bounds}}
      {:error, _reason} = error -> error
    end
  end

  defp main_scope_ready?(conversation) when is_map(conversation) do
    conversation["kind"] == "user_chat" and
      ConversationPGStore.question_state_complete?(conversation)
  end

  defp maybe_question_deciders_for_main_scope(conversation, messages, opts) do
    if opts[:scope] == "main" and main_scope_ready?(conversation) do
      pg_scope =
        ConversationPGStore.new(conversation["agent_group_id"], conversation["conversation_id"])

      load_presented_main_question_deciders(
        conversation,
        pg_scope,
        messages,
        opts[:open_question_ids]
      )
    else
      {:ok, []}
    end
  end

  defp load_presented_main_question_deciders(conversation, pg_scope, messages, open_question_ids) do
    ids =
      (question_root_ids(messages) ++ List.wrap(open_question_ids))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.take(1_200)

    case ids do
      [] ->
        {:ok, []}

      _ ->
        with {:ok, deciders} <- ConversationPGStore.question_deciders_for_roots(pg_scope, ids) do
          {:ok, present(conversation, deciders)}
        end
    end
  end

  defp question_root_ids(messages) when is_list(messages) do
    messages
    |> Enum.filter(
      &(is_map(&1) and &1["actor_type"] == "agent" and
          ConversationQuestion.question_block(&1["content"]) != nil)
    )
    |> Enum.map(& &1["message_id"])
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp load_thread_root_question_deciders(conversation, pg_scope, root, messages) do
    if ConversationPGStore.question_state_complete?(conversation) do
      page_msg_ids = MapSet.new(messages, & &1["message_id"])

      with {:ok, deciders} <-
             ConversationPGStore.winning_question_decider_for_root(
               pg_scope,
               root["message_id"],
               page_msg_ids
             ) do
        {:ok, present(conversation, deciders)}
      end
    else
      {:error, :question_state_indexing}
    end
  end

  defp maybe_put_question_answers(map, []), do: map

  defp maybe_put_question_answers(map, deciders) when is_list(deciders),
    do: Map.put(map, "question_answers", deciders)

  defp validate_indexed_position(_head_seq, _tail_seq, :tail), do: :ok

  defp validate_indexed_position(head_seq, tail_seq, {:after_seq, seq})
       when seq == 0 or (seq >= head_seq - 1 and seq <= tail_seq),
       do: :ok

  defp validate_indexed_position(_head_seq, _tail_seq, {:after_seq, _seq}),
    do: {:error, :range_gap}

  defp validate_indexed_position(head_seq, tail_seq, {_kind, seq})
       when tail_seq == 0 or seq < head_seq or seq > tail_seq,
       do: {:error, :not_found}

  defp validate_indexed_position(_head_seq, _tail_seq, {_kind, _seq}), do: :ok

  @doc """
  Keyset-paginated active threads for a `user_chat` conversation.
  """
  def list_group_conversation_threads(group_id, conversation_id, opts \\ []) do
    with {:ok, conversation} <- get_group_conversation_record(group_id, conversation_id),
         :ok <- require_user_chat_for_threads(conversation),
         {:ok, limit} <- message_page_limit(opts[:limit]),
         {:ok, cursor} <- SalixIM.ConversationThreads.decode_cursor(opts[:cursor]),
         {:ok, platform} <- validate_thread_platform(opts[:platform]) do
      if ConversationPGStore.question_state_complete?(conversation) do
        pg_scope = ConversationPGStore.new(group_id, conversation_id)

        with {:ok, page} <-
               ConversationPGStore.list_threads(
                 pg_scope,
                 limit: limit,
                 cursor: cursor,
                 platform: platform,
                 exclude_root_ids: opts[:exclude_root_ids] || [],
                 unread_filter: opts[:unread_filter]
               ) do
          {:ok, Map.put(page, "threads_indexed", true)}
        end
      else
        {:ok,
         %{
           "data" => [],
           "has_more" => false,
           "next_cursor" => nil,
           "threads_indexed" => false
         }}
      end
    end
  end

  defp validate_thread_platform(value) when value in [nil, ""], do: {:ok, nil}

  defp validate_thread_platform(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()

    if normalized == "comma" or
         normalized in SalixIM.Provider.OperationRegistry.home_providers() do
      {:ok, normalized}
    else
      {:error, {:bad_request, "unsupported platform filter"}}
    end
  end

  defp validate_thread_platform(_), do: {:error, {:bad_request, "unsupported platform filter"}}

  @doc """
  Returns the root message, thread summary, and paginated messages of a single
  thread in a `user_chat` conversation (hydrating both hot PG and S3 archives).
  """
  def get_group_conversation_thread_messages(
        group_id,
        conversation_id,
        root_message_id,
        opts \\ []
      ) do
    with {:ok, conversation} <- get_group_conversation_record(group_id, conversation_id),
         :ok <- require_user_chat_for_threads(conversation),
         :ok <- require_id(root_message_id, "root_message_id", &Ids.valid_message_id?/1),
         {:ok, position} <- message_page_position(opts),
         {:ok, limit} <- message_page_limit(opts[:limit]) do
      head_seq = conversation_head_seq(conversation)
      tail_seq = conversation_tail_seq(conversation)
      bounds = if tail_seq > 0, do: %{"head_seq" => head_seq, "tail_seq" => tail_seq}
      pg_scope = ConversationPGStore.new(group_id, conversation_id)

      with :ok <- validate_indexed_position(head_seq, tail_seq, position),
           {:ok, root, col_thread_root_id} <-
             ConversationPGStore.message_with_thread_col_by_id(pg_scope, root_message_id),
           :ok <- require_visible_thread_root(root),
           {:ok, summary} <-
             if(ConversationPGStore.question_state_complete?(conversation),
               do: ConversationPGStore.thread_summary(pg_scope, root_message_id),
               else: {:ok, nil}
             ),
           {:ok, %{messages: messages, has_older: has_older, has_newer: has_newer}} <-
             ConversationPGStore.thread_message_page(pg_scope, root_message_id, position, limit) do
        # Legacy fallback: pre-migration root with NULL DB column
        # `thread_root_message_id` won't be in the partial thread index yet.
        messages =
          if messages == [] and is_nil(col_thread_root_id) and
               legacy_root_matches_position?(root["seq"], position) do
            [root]
          else
            messages
          end

        covered = covered_span(messages)

        with {:ok, question_answers} <-
               if(
                 has_older and root["actor_type"] == "agent" and
                   ConversationQuestion.question_block(root["content"]) != nil,
                 do: load_thread_root_question_deciders(conversation, pg_scope, root, messages),
                 else: {:ok, []}
               ) do
          case present_for_transcript(conversation, [root], opts) do
            [presented_root] ->
              presented_messages = present_for_transcript(conversation, messages, opts)

              {:ok,
               %{
                 "root" => presented_root,
                 "thread_summary" => summary && Map.delete(summary, "_last_reply_at_us"),
                 "messages" => presented_messages,
                 "covered" => covered,
                 "has_older" => has_older,
                 "has_newer" => has_newer,
                 "bounds" => bounds
               }
               |> maybe_put_question_answers(question_answers)}

            _ ->
              {:error, :not_found}
          end
        end
      else
        {:error, :range_gap} -> {:error, {:range_gap, bounds}}
        {:error, _reason} = error -> error
      end
    end
  end

  defp require_visible_thread_root(root) do
    cond do
      not SalixIM.ConversationThreads.visible_thread_message?(root) ->
        {:error, :not_found}

      is_binary(root["thread_root_message_id"]) and
          root["thread_root_message_id"] != root["message_id"] ->
        {:error, {:bad_request, "root_message_id must be a thread root"}}

      true ->
        :ok
    end
  end

  defp legacy_root_matches_position?(_seq, :tail), do: true
  defp legacy_root_matches_position?(seq, {:before, cursor}), do: is_integer(seq) and seq < cursor
  defp legacy_root_matches_position?(seq, {:after, cursor}), do: is_integer(seq) and seq > cursor

  defp legacy_root_matches_position?(seq, {:after_seq, cursor}),
    do: is_integer(seq) and seq > cursor

  defp legacy_root_matches_position?(_seq, {:around, _cursor}), do: true

  def get_group_conversation_thread_summaries(_group_id, _conversation_id, []), do: {:ok, %{}}

  def get_group_conversation_thread_summaries(group_id, conversation_id, root_message_ids) do
    with {:ok, conversation} <- get_group_conversation_record(group_id, conversation_id) do
      if ConversationPGStore.question_state_complete?(conversation) do
        pg_scope = ConversationPGStore.new(group_id, conversation_id)

        with {:ok, summaries} <-
               ConversationPGStore.thread_summaries_by_roots(pg_scope, root_message_ids) do
          {:ok,
           Map.new(summaries, fn {root_id, summary} ->
             {root_id, Map.delete(summary, "_last_reply_at_us")}
           end)}
        end
      else
        {:ok, %{}}
      end
    end
  end

  def get_group_conversation_origin_thread_previews(group_id, conversation_id, parent_message_ids) do
    pg_scope = ConversationPGStore.new(group_id, conversation_id)
    ConversationPGStore.origin_thread_previews(pg_scope, parent_message_ids)
  end

  def count_group_conversation_unread_threads(
        group_id,
        conversation_id,
        baseline_seq,
        muted_ids \\ [],
        marked_unread_ids \\ [],
        read_overrides \\ []
      ) do
    with {:ok, conversation} <- get_group_conversation_record(group_id, conversation_id) do
      if ConversationPGStore.question_state_complete?(conversation) do
        pg_scope = ConversationPGStore.new(group_id, conversation_id)

        ConversationPGStore.count_unread_threads(
          pg_scope,
          baseline_seq,
          muted_ids,
          marked_unread_ids,
          read_overrides
        )
      else
        {:ok, 0}
      end
    end
  end

  defp require_user_chat_for_threads(%{"kind" => "user_chat"}), do: :ok

  defp require_user_chat_for_threads(_),
    do: {:error, {:bad_request, "threads are only supported on user_chat conversations"}}

  defp read_message_page(conversation, position, limit, opts) do
    head_seq = conversation_head_seq(conversation)
    tail_seq = conversation_tail_seq(conversation)
    bounds = if tail_seq > 0, do: %{"head_seq" => head_seq, "tail_seq" => tail_seq}

    with {:ok, {first_seq, last_seq}} <- message_page_range(head_seq, tail_seq, position, limit),
         {:ok, messages, covered} <-
           collect_message_page(conversation, first_seq, last_seq, opts[:require_contiguous]) do
      {:ok,
       %{
         "messages" => present_for_transcript(conversation, messages, opts),
         "covered" => covered,
         "has_older" => tail_seq > 0 and min(first_seq, last_seq + 1) > head_seq,
         "has_newer" => tail_seq > 0 and max(last_seq, first_seq - 1) < tail_seq,
         "bounds" => bounds
       }}
    else
      {:error, :range_gap} -> {:error, {:range_gap, bounds}}
      {:error, _reason} = error -> error
    end
  end

  defp collect_message_page(_conversation, first_seq, last_seq, _require_contiguous)
       when first_seq > last_seq,
       do: {:ok, [], nil}

  defp collect_message_page(conversation, first_seq, last_seq, true) do
    scope =
      ConversationPGStore.new(conversation["agent_group_id"], conversation["conversation_id"])

    with {:ok, snapshots} <-
           ConversationPGStore.message_snapshots(
             scope,
             "m.seq BETWEEN $3 AND $4 ORDER BY m.seq",
             [first_seq, last_seq]
           ),
         :ok <- check_message_snapshots(snapshots, first_seq, last_seq),
         {:ok, messages} <- ConversationArchive.hydrate_many(snapshots) do
      {:ok, messages, %{"first_seq" => first_seq, "last_seq" => last_seq}}
    else
      {:error, :archive_incomplete} -> {:error, :range_gap}
      {:error, _reason} = error -> error
    end
  end

  defp collect_message_page(conversation, first_seq, last_seq, _require_contiguous) do
    with {:ok, messages} <- collect_messages(conversation, first_seq, last_seq - first_seq + 1),
         do: {:ok, messages, covered_span(messages)}
  end

  defp check_message_snapshots(snapshots, first_seq, last_seq) do
    if length(snapshots) == last_seq - first_seq + 1 and
         Enum.all?(Enum.with_index(snapshots, first_seq), fn {snapshot, seq} ->
           snapshot.seq == seq
         end),
       do: :ok,
       else: {:error, :range_gap}
  end

  defp covered_span([]), do: nil

  defp covered_span([first | _] = messages),
    do: %{"first_seq" => first["seq"], "last_seq" => List.last(messages)["seq"]}

  defp message_page_position(opts) do
    positions =
      [
        before: opts[:before],
        after: opts[:after],
        around: opts[:around],
        after_seq: opts[:after_seq]
      ]
      # A nested query parameter arrives as a map or list; it is present, and
      # the parse below rejects it.
      |> Enum.reject(fn {_key, value} ->
        is_nil(value) or (is_binary(value) and String.trim(value) == "")
      end)

    case positions do
      [] ->
        {:ok, :tail}

      [{:after_seq, value}] when is_integer(value) and value >= 0 ->
        {:ok, {:after_seq, value}}

      [{:after_seq, _value}] ->
        {:error, {:bad_request, "after_seq must be a non-negative integer"}}

      [{key, value}] ->
        case parse_positive_integer(value) do
          {:ok, seq} -> {:ok, {key, seq}}
          :error -> {:error, {:bad_request, "#{key} must be a positive integer"}}
        end

      many ->
        options =
          if Keyword.has_key?(many, :after_seq),
            do: "before, after, around, after_seq",
            else: "before, after, around"

        {:error, {:bad_request, "at most one of #{options} is allowed"}}
    end
  end

  defp message_page_limit(value) when value in [nil, ""], do: {:ok, @message_page_default_limit}

  defp message_page_limit(value) do
    case parse_positive_integer(value) do
      {:ok, limit} -> {:ok, min(limit, @message_page_max_limit)}
      :error -> {:error, {:bad_request, "limit must be a positive integer"}}
    end
  end

  defp parse_positive_integer(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp parse_positive_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {integer, ""} when integer > 0 -> {:ok, integer}
      _ -> :error
    end
  end

  defp parse_positive_integer(_value), do: :error

  # The page is an inclusive seq range inside the Conversation head and tail.
  # An empty range has `last_seq = first_seq - 1`. The position is checked
  # against this Conversation's own head and tail, so a seq from another
  # Conversation cannot address a Message outside this one.
  defp message_page_range(head_seq, tail_seq, position, limit) do
    case position do
      :tail when tail_seq == 0 ->
        {:ok, {1, 0}}

      :tail ->
        {:ok, {max(tail_seq - limit + 1, head_seq), tail_seq}}

      {:after_seq, seq} when seq == 0 or (seq >= head_seq - 1 and seq <= tail_seq) ->
        first_seq = max(seq + 1, head_seq)
        {:ok, {first_seq, min(first_seq + limit - 1, tail_seq)}}

      {:after_seq, _seq} ->
        {:error, :range_gap}

      {_kind, seq} when tail_seq == 0 or seq < head_seq or seq > tail_seq ->
        {:error, :not_found}

      {:before, seq} ->
        {:ok, {max(seq - limit, head_seq), seq - 1}}

      {:after, seq} ->
        {:ok, {seq + 1, min(seq + limit, tail_seq)}}

      {:around, seq} ->
        first_seq = seq - div(limit - 1, 2)
        first_seq = first_seq |> min(tail_seq - limit + 1) |> max(head_seq)
        {:ok, {first_seq, min(first_seq + limit - 1, tail_seq)}}
    end
  end

  def group_conversation_message_exists?(group_id, conversation_id, message_id) do
    match?({:ok, _message}, get_group_conversation_message(group_id, conversation_id, message_id))
  end

  def get_group_conversation_message(group_id, conversation_id, message_id, opts \\ []) do
    with {:ok, conversation} <- get_group_conversation_record(group_id, conversation_id),
         :ok <- require_id(message_id, "message_id", &Ids.valid_message_id?/1),
         {:ok, pointer} <- message_pointer_by_id(group_id, conversation_id, message_id),
         {:ok, message} <-
           message_from_pointer(group_id, conversation_id, pointer, message_id: message_id) do
      presented =
        if Keyword.get(opts, :reply_previews, false),
          do: present_for_transcript(conversation, [message], opts),
          else: present(conversation, [message])

      case presented do
        [item] -> {:ok, item}
        _ -> {:error, :not_found}
      end
    end
  end

  @doc """
  Returns the committed `message_id` for a `client_request_id` in the given
  conversation via the indexed `request_identity` column, or `{:error, :not_found}`.
  """
  @spec get_group_conversation_message_id_by_client_request_id(
          String.t(),
          String.t(),
          String.t()
        ) :: {:ok, String.t()} | {:error, term()}
  def get_group_conversation_message_id_by_client_request_id(
        group_id,
        conversation_id,
        client_request_id
      )
      when is_binary(group_id) and is_binary(conversation_id) and
             is_binary(client_request_id) do
    identity = ConversationMessage.request_identity(%{"client_request_id" => client_request_id})

    if is_binary(identity) do
      case ConversationPGStore.identity_by_request_identity(
             ConversationPGStore.new(group_id, conversation_id),
             identity
           ) do
        {:ok, %{"message_id" => message_id, "seq" => seq, "tombstone" => false}}
        when is_binary(message_id) and is_integer(seq) ->
          {:ok, message_id}

        {:ok, _} ->
          {:error, :not_found}

        error ->
          error
      end
    else
      {:error, :not_found}
    end
  end

  @doc false
  @spec task_search_content_window(map()) :: {:ok, map()} | {:error, term()}
  def task_search_content_window(
        %{
          "kind" => "agent_task",
          "agent_group_id" => group_id,
          "conversation_id" => conversation_id
        } = conversation
      ) do
    tail_seq = conversation_tail_seq(conversation)
    head_seq = conversation_head_seq(conversation)

    if tail_seq == 0 do
      with {:ok, window} <- SearchDocumentEnvelope.message_window([], head_seq, tail_seq) do
        {:ok, Map.merge(window, %{source_bytes: 0, segment_count: 0})}
      end
    else
      start_seq = SearchDocumentEnvelope.message_window_start(head_seq, tail_seq)

      with {:ok, messages} <-
             ConversationPGStore.messages(
               ConversationPGStore.new(group_id, conversation_id),
               start_seq,
               tail_seq,
               SearchDocumentEnvelope.message_slots()
             ),
           {:ok, slots} <- project_task_search_slots(messages) do
        finish_task_search_window(
          Enum.reverse(slots),
          head_seq,
          tail_seq,
          Enum.sum(Enum.map(messages, &:erlang.external_size/1)),
          0
        )
      end
    end
  end

  def task_search_content_window(_conversation), do: {:error, :not_agent_task}

  @doc """
  The Task-search entries of the appended Messages `from_seq..tail` of a Task,
  oldest first, for an incremental projection write. The range is at most one
  projection window and must end in `tail_message_id`. Any other shape is
  `{:error, :requires_rebuild}`.
  """
  @spec task_search_appended_messages(map(), term(), String.t()) ::
          {:ok, [SearchDocumentEnvelope.message_entry()]} | {:error, term()}
  def task_search_appended_messages(
        %{
          "kind" => "agent_task",
          "agent_group_id" => group_id,
          "conversation_id" => conversation_id
        } = conversation,
        from_seq,
        tail_message_id
      ) do
    tail_seq = conversation_tail_seq(conversation)

    with true <- is_integer(from_seq) and from_seq > 0 and from_seq <= tail_seq,
         true <- from_seq >= conversation_head_seq(conversation),
         count = tail_seq - from_seq + 1,
         true <- count <= SearchDocumentEnvelope.message_slots(),
         {:ok, messages} <-
           ConversationPGStore.messages(
             ConversationPGStore.new(group_id, conversation_id),
             from_seq,
             tail_seq,
             count
           ),
         true <- Enum.map(messages, & &1["seq"]) == Enum.to_list(from_seq..tail_seq),
         true <- List.last(messages)["message_id"] == tail_message_id,
         {:ok, slots} <- project_task_search_slots(messages) do
      {:ok, for(%{message: message} when not is_nil(message) <- slots, do: message)}
    else
      false -> {:error, :requires_rebuild}
      {:error, _reason} = error -> error
    end
  end

  def task_search_appended_messages(_conversation, _from_seq, _tail_message_id),
    do: {:error, :not_agent_task}

  def group_conversation_delivery_status(group_id, conversation_id, opts \\ []) do
    with {:ok, conversation} <- get_group_conversation_record(group_id, conversation_id),
         :ok <-
           validate_optional_id(
             opts[:participant_id],
             "participant_id",
             &Ids.valid_participant_id?/1
           ),
         :ok <- validate_optional_id(opts[:message_id], "message_id", &Ids.valid_message_id?/1),
         {:ok, limit} <- strict_limit(opts[:limit]),
         participant_id <- trim(opts[:participant_id]),
         message_id <- trim(opts[:message_id]),
         {:ok, participant} <-
           delivery_status_participant(conversation, participant_id),
         {:ok, records} <-
           delivery_records(group_id, conversation_id, participant_id, message_id, limit) do
      deliveries =
        records
        |> Enum.filter(&delivery_matches?(&1, participant_id, message_id))
        |> Enum.sort_by(
          &{&1["updated_at"] || &1["created_at"] || 0, &1["message_id"] || ""},
          :desc
        )
        |> Enum.take(limit)
        |> Enum.map(&project_delivery(retire_old_pending_delivery(&1, conversation)))

      {:ok,
       %{
         "agent_group_id" => group_id,
         "conversation_id" => conversation_id,
         "participant_id" => participant_id,
         "message_id" => message_id,
         "participant" => project_participant_diagnostic(participant),
         "source_progress" => participant_source_progress(participant),
         "deliveries" => deliveries,
         "limit" => limit
       }
       |> strip_empty()}
    end
  end

  def list_conversation_pins(group_id, tenant_id, opts \\ []) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id),
         {:ok, limit} <- pin_limit(opts[:limit]),
         {:ok, cursor} <- decode_pin_cursor(opts[:cursor], group_id),
         {:ok, pins} <- read_live_pins(group_id) do
      pins =
        pins
        |> Enum.sort_by(&pin_sort_key/1, :desc)
        |> after_pin_cursor(cursor)

      {selected, rest} = Enum.split(pins, limit)

      {:ok,
       %{"data" => selected, "has_more" => rest != []}
       |> put_optional(
         "next_cursor",
         if(rest != [], do: encode_pin_cursor(group_id, List.last(selected)))
       )}
    end
  end

  @doc """
  Read activity for an already-bounded participant snapshot.

  Slow or unavailable activity projections are omitted; participant storage
  itself has already been read by the caller and is not reinterpreted here.
  """
  def group_conversation_participant_statuses(group_id, conversation_id, participants)
      when is_list(participants) do
    cond do
      not (Ids.valid_group_id?(group_id) and Ids.valid_conversation_id?(conversation_id)) ->
        {:error, {:bad_request, "invalid conversation_id"}}

      length(participants) > @participant_limit ->
        {:error,
         {:bad_request, "participants must contain at most #{@participant_limit} entries"}}

      true ->
        statuses =
          participants
          |> Enum.filter(&valid_participant?/1)
          |> SystemsClock.async_stream(
            fn participant ->
              id = participant["participant_id"]

              {id,
               ConversationParticipantActivity.read(
                 group_id,
                 conversation_id,
                 id,
                 participant
               )}
            end,
            ordered: false,
            max_concurrency: @participant_status_read_concurrency,
            timeout: @participant_status_read_timeout,
            on_timeout: :kill_task
          )
          |> Enum.reduce(%{}, fn
            {:ok, {id, {:ok, status}}}, acc -> Map.put(acc, id, status)
            _unavailable, acc -> acc
          end)

        {:ok, statuses}
    end
  end

  defp read_live_pins(group_id) do
    with {:ok, pins} <- read_pin_aggregate(group_id) do
      Enum.reduce_while(pins, {:ok, []}, fn pin, {:ok, acc} ->
        case get_group_conversation(group_id, pin["conversation_id"]) do
          {:ok, _conversation} ->
            {:cont, {:ok, [pin_json(pin) | acc]}}

          {:error, :not_found} ->
            {:cont, {:ok, acc}}

          {:error, _reason} = error ->
            {:halt, error}
        end
      end)
      |> case do
        {:ok, live} -> {:ok, Enum.reverse(live)}
        {:error, _reason} = error -> error
      end
    end
  end

  @doc """
  Read the stored per-bucket Task order for a Group.

  The order is a client-authored arrangement: buckets are opaque client
  vocabulary and ids may reference Tasks that have since moved on — readers
  layer the order over the live list rather than treating it as membership.
  """
  def get_task_order(group_id, tenant_id) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id) do
      case CasRecord.get(
             Keys.ctl_task_order_aggregate(group_id),
             :invalid_task_order_aggregate
           ) do
        {:ok, aggregate} ->
          case ConversationGroupActor.validate_task_order_aggregate(aggregate, group_id) do
            :ok -> {:ok, %{"orders" => aggregate["orders"]}}
            {:error, _reason} = error -> error
          end

        {:error, :not_found} ->
          {:ok, %{"orders" => %{}}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp read_pin_aggregate(group_id) do
    case CasRecord.get(Keys.ctl_conversation_pins_aggregate(group_id), :invalid_pin_aggregate) do
      {:ok, %{"agent_group_id" => ^group_id, "pins" => pins}} when is_list(pins) ->
        if length(pins) <= @pin_limit and Enum.all?(pins, &valid_pin?(&1, group_id)),
          do: {:ok, pins},
          else: {:error, :invalid_pin_aggregate}

      {:ok, _invalid} ->
        {:error, :invalid_pin_aggregate}

      {:error, :not_found} ->
        {:ok, []}

      {:error, _reason} = error ->
        error
    end
  end

  defp valid_pin?(pin, group_id) do
    is_map(pin) and pin["agent_group_id"] == group_id and
      Ids.valid_conversation_id?(pin["conversation_id"]) and is_integer(pin["pinned_at"]) and
      is_integer(pin["created_at"]) and is_integer(pin["updated_at"])
  end

  defp pin_json(pin),
    do: Map.take(pin, ~w(agent_group_id conversation_id pinned_at created_at updated_at))

  defp pin_limit(value) when value in [nil, ""], do: {:ok, @pin_limit}
  defp pin_limit(value) when is_integer(value) and value in 1..@pin_limit, do: {:ok, value}

  defp pin_limit(value) when is_integer(value),
    do: {:error, {:bad_request, "limit must be <= #{@pin_limit}"}}

  defp pin_limit(_value), do: {:error, {:bad_request, "limit must be a positive integer"}}

  defp decode_pin_cursor(value, _group_id) when value in [nil, ""], do: {:ok, nil}

  defp decode_pin_cursor(cursor, group_id) do
    with {:ok, json} <- Base.url_decode64(to_string(cursor), padding: false),
         {:ok,
          %{
            "agent_group_id" => ^group_id,
            "pinned_at" => pinned_at,
            "conversation_id" => conversation_id
          }}
         when is_integer(pinned_at) and is_binary(conversation_id) <- Jason.decode(json) do
      {:ok, {pinned_at, conversation_id}}
    else
      _ -> {:error, {:bad_request, "invalid cursor"}}
    end
  end

  defp encode_pin_cursor(group_id, pin) do
    %{
      "agent_group_id" => group_id,
      "pinned_at" => pin["pinned_at"],
      "conversation_id" => pin["conversation_id"]
    }
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp after_pin_cursor(pins, nil), do: pins
  defp after_pin_cursor(pins, cursor), do: Enum.filter(pins, &(pin_sort_key(&1) < cursor))
  defp pin_sort_key(pin), do: {pin["pinned_at"], pin["conversation_id"]}

  defp strict_archive_filter(nil), do: {:ok, "include"}
  defp strict_archive_filter(mode) when mode in ["exclude", "only", "include"], do: {:ok, mode}
  defp strict_archive_filter(_other), do: {:error, {:bad_request, "invalid archive filter"}}

  defp strict_status_filters(nil, nil), do: {:ok, nil}

  defp strict_status_filters(status, nil) when is_binary(status) do
    if SalixIM.TaskStatus.valid?(status),
      do: {:ok, [status]},
      else: {:error, {:bad_request, "invalid status filter"}}
  end

  defp strict_status_filters(nil, statuses) when is_list(statuses) and statuses != [] do
    if Enum.all?(statuses, &SalixIM.TaskStatus.valid?/1),
      do: {:ok, Enum.uniq(statuses)},
      else: {:error, {:bad_request, "invalid status filter"}}
  end

  defp strict_status_filters(_status, _statuses),
    do: {:error, {:bad_request, "invalid status filter"}}

  # Group/kind/status and list position are canonical query columns.
  defp list_conversation_records(group_id, cursor, limit, kind, active_since, archive, statuses) do
    {timestamp, id} = cursor || {nil, ""}

    archive_sql =
      case archive do
        "exclude" -> " AND status IS DISTINCT FROM 'archived'"
        "only" -> " AND status = 'archived'"
        "include" -> ""
      end

    filters =
      [
        {"kind=", kind, ""},
        {"COALESCE(list_timestamp,0)>=", active_since, ""},
        {"status = ANY(", statuses, "::text[])"}
      ]
      |> Enum.reject(fn {_prefix, value, _suffix} -> is_nil(value) end)

    condition =
      filters
      |> Enum.with_index(5)
      |> Enum.map_join(fn {{prefix, _value, suffix}, index} ->
        " AND #{prefix}$#{index}#{suffix}"
      end)

    params = [group_id, timestamp, id, limit] ++ Enum.map(filters, &elem(&1, 1))

    case SalixStore.Repo.query(
           """
           SELECT conversation_id,metadata,kind,status,updated_at,message_tail_seq,
                  message_head_seq,log_start_seq,provider_status_version,membership_revision,
                  deleted_at,list_timestamp
           FROM salix_conversations WHERE group_id=$1 AND revision>0 AND deleted_at IS NULL
             AND ($2::bigint IS NULL OR COALESCE(list_timestamp,0)<$2 OR
                  (COALESCE(list_timestamp,0)=$2 AND conversation_id COLLATE "C">$3))
             #{archive_sql}#{condition}
           ORDER BY COALESCE(list_timestamp,0) DESC,conversation_id COLLATE "C" ASC LIMIT $4
           """,
           params
         ) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &decode_conversation_row(group_id, &1))}
      _ -> {:error, :unavailable}
    end
  end

  defp list_multi_group_conversation_records(
         group_ids,
         cursor,
         limit,
         kind,
         active_since,
         archive,
         statuses,
         conversation_ids
       ) do
    {timestamp, id} = cursor || {nil, ""}

    archive_sql =
      case archive do
        "exclude" -> " AND status IS DISTINCT FROM 'archived'"
        "only" -> " AND status = 'archived'"
        "include" -> ""
      end

    valid_conv_ids =
      if is_list(conversation_ids) do
        conversation_ids |> Enum.filter(&Ids.valid_conversation_id?/1) |> Enum.uniq()
      else
        nil
      end

    if valid_conv_ids == [] do
      {:ok, []}
    else
      filters =
        [
          {"kind=", kind, ""},
          {"COALESCE(list_timestamp,0)>=", active_since, ""},
          {"status = ANY(", statuses, "::text[])"},
          {"conversation_id = ANY(", valid_conv_ids, "::text[])"}
        ]
        |> Enum.reject(fn {_prefix, value, _suffix} -> is_nil(value) end)

      condition =
        filters
        |> Enum.with_index(5)
        |> Enum.map_join(fn {{prefix, _value, suffix}, index} ->
          " AND #{prefix}$#{index}#{suffix}"
        end)

      params = [group_ids, timestamp, id, limit] ++ Enum.map(filters, &elem(&1, 1))

      case SalixStore.Repo.query(
             """
             SELECT group_id,conversation_id,metadata,kind,status,updated_at,message_tail_seq,
                    message_head_seq,log_start_seq,provider_status_version,membership_revision,
                    deleted_at,list_timestamp
             FROM salix_conversations WHERE group_id = ANY($1::text[]) AND revision>0 AND deleted_at IS NULL
               AND ($2::bigint IS NULL OR COALESCE(list_timestamp,0)<$2 OR
                    (COALESCE(list_timestamp,0)=$2 AND conversation_id COLLATE "C">$3))
               #{archive_sql}#{condition}
             ORDER BY COALESCE(list_timestamp,0) DESC,conversation_id COLLATE "C" ASC LIMIT $4
             """,
             params
           ) do
        {:ok, %{rows: rows}} ->
          {:ok,
           Enum.map(rows, fn [row_group_id | rest] ->
             decode_conversation_row(row_group_id, rest)
           end)}

        _ ->
          {:error, :unavailable}
      end
    end
  end

  defp decode_conversation_row(group_id, [
         id,
         payload,
         kind,
         status,
         updated,
         tail,
         head,
         start,
         provider,
         membership,
         deleted,
         _timestamp
       ]) do
    ConversationPGStore.decode_projection(group_id, id, payload, %{
      "kind" => kind,
      "status" => status,
      "updated_at" => updated,
      "message_tail_seq" => tail,
      "message_head_seq" => head,
      "log_start_seq" => start,
      "provider_status_version" => provider,
      "membership_revision" => membership,
      "deleted_at" => deleted
    })
  end

  # Participant reads.

  defp participant_page(group_id, conversation_id, opts) do
    limit = clamp_limit(opts[:limit], @participant_page_limit, @participant_page_limit)

    with {:ok, cursor} <- decode_participant_cursor(opts[:cursor]),
         {:ok, records} <-
           ConversationParticipantPGStore.page(group_id, conversation_id, cursor, limit + 1) do
      {selected, rest} = Enum.split(records, limit)

      {:ok,
       %{
         data: selected,
         has_more: rest != [],
         next_cursor:
           if(rest != [],
             do:
               selected
               |> List.last()
               |> Map.fetch!("participant_id")
               |> encode_participant_cursor()
           )
       }}
    end
  end

  defp get_participant(group_id, conversation_id, participant_id) do
    case ConversationParticipantPGStore.read(
           ConversationParticipantPGStore.new(group_id, conversation_id, participant_id)
         ) do
      {:ok, %{"deleted_at" => deleted_at}, _} when not is_nil(deleted_at) -> {:error, :not_found}
      {:ok, record, _} -> {:ok, record}
      error -> error
    end
  end

  # Message reads.

  defp list_messages(conversation, opts) do
    with :ok <- validate_optional_id(opts[:after_id], "after_id", &Ids.valid_message_id?/1),
         :ok <- validate_optional_id(opts[:through_id], "through_id", &Ids.valid_message_id?/1),
         :ok <- validate_optional_seq(opts[:after_seq]),
         {:ok, limit} <- strict_limit(opts[:limit]),
         {:ok, tail} <- optional_limit(opts[:tail]) do
      group_id = conversation["agent_group_id"]
      conversation_id = conversation["conversation_id"]

      cond do
        trim(opts[:through_id]) != "" ->
          message_id = opts[:through_id]

          with {:ok, pointer} <- message_pointer_by_id(group_id, conversation_id, message_id),
               {:ok, _target} <-
                 message_from_pointer(group_id, conversation_id, pointer, message_id: message_id) do
            start_seq = max(pointer["seq"] - limit + 1, conversation_head_seq(conversation))
            collect_messages(conversation, start_seq, pointer["seq"] - start_seq + 1)
          end

        opts[:scope] == "main" and main_scope_ready?(conversation) ->
          pg_scope = ConversationPGStore.new(group_id, conversation_id)

          cond do
            is_integer(tail) ->
              with {:ok, %{messages: messages}} <-
                     ConversationPGStore.main_timeline_page(pg_scope, :tail, tail) do
                messages =
                  if is_integer(opts[:after_seq]),
                    do:
                      Enum.filter(
                        messages,
                        &(is_integer(&1["seq"]) and &1["seq"] > opts[:after_seq])
                      ),
                    else: messages

                {:ok, messages}
              end

            is_integer(opts[:after_seq]) ->
              with {:ok, %{messages: messages}} <-
                     ConversationPGStore.main_timeline_page(
                       pg_scope,
                       {:after_seq, opts[:after_seq]},
                       limit
                     ) do
                {:ok, messages}
              end

            true ->
              with {:ok, %{messages: messages}} <-
                     ConversationPGStore.main_timeline_page(pg_scope, :tail, limit) do
                {:ok, messages}
              end
          end

        is_integer(tail) ->
          tail_seq = conversation_tail_seq(conversation)
          start_seq = max(tail_seq - tail + 1, conversation_head_seq(conversation))

          start_seq =
            if is_integer(opts[:after_seq]),
              do: max(start_seq, opts[:after_seq] + 1),
              else: start_seq

          collect_messages(
            conversation,
            start_seq,
            min(max(tail_seq - start_seq + 1, 0), tail)
          )

        is_integer(opts[:after_seq]) ->
          collect_messages(
            conversation,
            max(opts[:after_seq] + 1, conversation_head_seq(conversation)),
            limit
          )

        trim(opts[:after_id]) != "" ->
          after_id = trim(opts[:after_id])

          with {:ok, pointer} <- message_pointer_by_id(group_id, conversation_id, after_id),
               {:ok, _target} <-
                 message_from_pointer(
                   group_id,
                   conversation_id,
                   pointer,
                   message_id: after_id
                 ) do
            collect_messages(conversation, pointer["seq"] + 1, limit)
          else
            {:error, :not_found} -> {:ok, []}
            {:error, _reason} = error -> error
          end

        true ->
          collect_messages(conversation, conversation_head_seq(conversation), limit)
      end
    end
  end

  defp collect_messages(_conversation, _start_seq, 0), do: {:ok, []}

  defp collect_messages(conversation, start_seq, limit) do
    group_id = conversation["agent_group_id"]
    conversation_id = conversation["conversation_id"]
    tail_seq = conversation_tail_seq(conversation)

    cond do
      tail_seq == 0 or start_seq > tail_seq ->
        {:ok, []}

      start_seq <= 0 ->
        {:error, :invalid_message_sequence}

      true ->
        ConversationPGStore.messages(
          ConversationPGStore.new(group_id, conversation_id),
          start_seq,
          tail_seq,
          limit
        )
    end
  end

  defp project_task_search_slots(messages) do
    Enum.reduce_while(messages, {:ok, []}, fn message, {:ok, acc} ->
      result =
        SearchDocumentEnvelope.message_slot(%{
          id: message["message_id"],
          seq: message["seq"],
          created_at: ConversationSearch.epoch_ms(message["created_at"]),
          content: ConversationMessage.visible_text(message)
        })

      case result do
        {:ok, slot} -> {:cont, {:ok, [slot | acc]}}
        {:error, _reason} -> {:halt, {:error, :invalid_task_search_message}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      {:error, _reason} = error -> error
    end
  end

  defp finish_task_search_window(
         newest_first_slots,
         head_seq,
         tail_seq,
         source_bytes,
         segment_count
       ) do
    with {:ok, window} <-
           SearchDocumentEnvelope.message_window(
             Enum.reverse(newest_first_slots),
             head_seq,
             tail_seq
           ) do
      {:ok,
       Map.merge(window, %{
         source_bytes: source_bytes,
         segment_count: segment_count
       })}
    end
  end

  defp message_pointer_by_id(group_id, conversation_id, message_id) do
    case ConversationPGStore.identity_by_id(
           ConversationPGStore.new(group_id, conversation_id),
           message_id
         ) do
      {:ok, %{"seq" => seq, "tombstone" => false} = identity} when is_integer(seq) ->
        {:ok, identity}

      {:ok, _} ->
        {:error, :not_found}

      error ->
        error
    end
  end

  defp message_from_pointer(group_id, conversation_id, pointer, _expected) do
    ConversationPGStore.message_by_id(
      ConversationPGStore.new(group_id, conversation_id),
      pointer["message_id"]
    )
  end

  # Delivery diagnostic reads.

  defp delivery_status_participant(_conversation, ""), do: {:ok, nil}

  defp delivery_status_participant(conversation, participant_id) do
    case get_participant(
           conversation["agent_group_id"],
           conversation["conversation_id"],
           participant_id
         ) do
      {:error, :not_found} -> {:ok, nil}
      other -> other
    end
  end

  defp delivery_records(group_id, conversation_id, participant_id, message_id, limit) do
    cond do
      participant_id != "" and message_id != "" ->
        delivery_id = Enum.join([group_id, conversation_id, message_id, participant_id], ":")

        case ConversationParticipantPGStore.read_delivery(
               ConversationParticipantPGStore.new(group_id, conversation_id, participant_id),
               delivery_id
             ) do
          {:ok, record, _} -> {:ok, [record]}
          {:error, :not_found} -> {:ok, []}
          error -> error
        end

      participant_id != "" ->
        participant_delivery_records(group_id, conversation_id, participant_id, limit)

      true ->
        with {:ok, page} <- participant_page(group_id, conversation_id, limit: limit) do
          Enum.reduce_while(page.data, {:ok, []}, fn participant, {:ok, records} ->
            remaining = limit - length(records)

            if remaining <= 0 do
              {:halt, {:ok, records}}
            else
              case participant_delivery_records(
                     group_id,
                     conversation_id,
                     participant["participant_id"],
                     remaining
                   ) do
                {:ok, more} -> {:cont, {:ok, records ++ more}}
                {:error, reason} -> {:halt, {:error, reason}}
              end
            end
          end)
        end
    end
  end

  defp participant_delivery_records(group_id, conversation_id, participant_id, limit) do
    case SalixStore.Repo.query(
           "SELECT payload FROM salix_conversation_deliveries WHERE group_id=$1 AND conversation_id=$2 AND participant_id=$3 ORDER BY delivery_id COLLATE \"C\" LIMIT $4",
           [group_id, conversation_id, participant_id, limit]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, fn [payload] -> :erlang.binary_to_term(payload, [:safe]) end)}

      _ ->
        {:error, :unavailable}
    end
  end

  defp delivery_matches?(record, participant_id, message_id) do
    (participant_id == "" or trim(record["participant_id"]) == participant_id) and
      (message_id == "" or trim(record["message_id"]) == message_id)
  end

  # One explicit Participant reads one Session and at most two retirement facts.
  # Aggregate reports do not fan out across Agent runtimes.
  defp participant_source_progress(%{"actor_type" => "agent"} = participant) do
    with {:ok, agent} <- GroupDirectory.get_agent(participant["agent_id"]),
         session when is_binary(session) <-
           if(agent["role"] == "router",
             do: agent["router_session_id"],
             else: get_in(participant, ["payload", "session_id"])
           ),
         {:ok, progress} <-
           AgentDelivery.conversation_progress(
             participant["agent_id"],
             session,
             participant["participant_id"]
           ) do
      progress ||
        %{"status" => "not_admitted", "start_seq" => participant["source_start_seq"] || 0}
    else
      {:error, :conversation_source_retired} -> %{"status" => "retired"}
      _ -> %{"status" => "unavailable"}
    end
  end

  defp participant_source_progress(_), do: nil

  defp project_participant_diagnostic(nil), do: nil

  defp project_participant_diagnostic(participant) do
    payload = participant["payload"] || %{}

    %{
      "participant_id" => participant["participant_id"],
      "actor_type" => participant["actor_type"],
      "agent_id" => participant["agent_id"],
      "provider" => participant["provider"],
      "state" => participant["state"],
      "notification_filter" => participant["notification_filter"],
      "delivery_cursor_seq" => participant["delivery_cursor_seq"],
      "session_id" => payload["session_id"],
      "connect_id" => payload["connect_id"],
      "channel_id" => payload["channel_id"],
      "thread_ts" => payload["thread_ts"]
    }
    |> strip_empty()
  end

  defp retire_old_pending_delivery(record, conversation) do
    floor = conversation["log_start_seq"]

    if record["status"] in ~w(pending retry_waiting delivering) and
         (not is_integer(record["message_seq"]) or not is_integer(floor) or
            record["message_seq"] <= floor) do
      record
      |> Map.put("status", if(record["status"] == "delivering", do: "unknown", else: "cancelled"))
      |> Map.put("last_error", "pre_cutover_backlog_discarded")
    else
      record
    end
  end

  defp project_delivery(record) do
    %{
      "delivery_id" => record["delivery_id"],
      "delivery_kind" => record["notification_kind"] || record["delivery_kind"],
      "status" => record["status"],
      "conversation_id" => record["conversation_id"],
      "message_id" => record["message_id"],
      "participant_id" => record["participant_id"],
      "participant_actor_type" => record["participant_actor_type"],
      "participant_role_label" => record["participant_role_label"],
      "participant_agent_id" => record["participant_agent_id"],
      "participant_provider" => record["participant_provider"],
      "participant_payload" => record["participant_payload"],
      "source_actor_type" => record["source_actor_type"],
      "source_participant_id" => record["source_participant_id"],
      "source_agent_id" => record["source_agent_id"],
      "source_user_id" => record["source_user_id"],
      "created_at" => record["created_at"],
      "updated_at" => record["updated_at"],
      "delivery" =>
        %{
          "delivery_status" => record["delivery_status"],
          "delivered_at" => record["delivered_at"],
          "attempts" => record["attempts"],
          "last_error" => record["last_error"],
          "delivery_result" => record["delivery_result"]
        }
        |> strip_empty()
    }
    |> strip_empty()
  end

  # Bounded search projection.

  defp search_records(conversations, q) do
    Enum.reduce_while(conversations, {:ok, []}, fn conversation, {:ok, hits} ->
      with {:ok, messages} <-
             list_group_conversation_messages(
               conversation["agent_group_id"],
               conversation["conversation_id"],
               tail: @search_message_limit
             ) do
        {:cont,
         {:ok,
          hits ++
            title_hits(conversation, q) ++
            Enum.flat_map(messages, &message_hits(conversation, &1, q))}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp search_records_by_keywords(conversations, normalized_query, terms) do
    Enum.reduce_while(conversations, {:ok, []}, fn conversation, {:ok, hits} ->
      with {:ok, messages} <-
             list_group_conversation_messages(
               conversation["agent_group_id"],
               conversation["conversation_id"],
               tail: @search_message_limit
             ) do
        candidates =
          [keyword_title_hit(conversation, normalized_query, terms)] ++
            Enum.map(
              messages,
              &keyword_message_hit(conversation, &1, normalized_query, terms)
            )

        case candidates
             |> Enum.reject(&is_nil/1)
             |> Enum.max_by(&search_sort_key/1, fn -> nil end) do
          nil -> {:cont, {:ok, hits}}
          hit -> {:cont, {:ok, [hit | hits]}}
        end
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp keyword_title_hit(conversation, normalized_query, terms) do
    title = to_string(conversation["title"] || "")

    keyword_hit(title, normalized_query, terms, fn matched_terms, snippet_query ->
      %{
        "conversation_id" => conversation["conversation_id"],
        "conversation_kind" => conversation["kind"],
        "title" => title,
        "role" => "conversation",
        "created_at" => conversation["updated_at"] || conversation["created_at"] || 0,
        "updated_at" => conversation["updated_at"] || conversation["created_at"] || 0,
        "snippet" => snippet(title, snippet_query),
        "score" => length(matched_terms),
        "source" => "live"
      }
    end)
  end

  defp keyword_message_hit(conversation, message, normalized_query, terms) do
    text = ConversationMessage.visible_text(message)

    keyword_hit(text, normalized_query, terms, fn matched_terms, snippet_query ->
      %{
        "conversation_id" => conversation["conversation_id"],
        "conversation_kind" => conversation["kind"],
        "title" => conversation["title"] || "",
        "message_id" => message["message_id"],
        "role" => message["role_label"] || message["actor_type"] || "message",
        "created_at" => message["created_at"] || conversation["updated_at"] || 0,
        "updated_at" => conversation["updated_at"] || 0,
        "snippet" => snippet(text, snippet_query),
        "score" => length(matched_terms),
        "source" => "live"
      }
    end)
  end

  defp keyword_hit("", _normalized_query, _terms, _build), do: nil

  defp keyword_hit(text, normalized_query, terms, build) do
    downcased = String.downcase(text)
    matched_terms = Enum.filter(terms, &String.contains?(downcased, &1))

    if matched_terms == [] do
      nil
    else
      snippet_query =
        if String.contains?(downcased, normalized_query),
          do: normalized_query,
          else: hd(matched_terms)

      build.(matched_terms, snippet_query)
    end
  end

  defp title_hits(conversation, q) do
    title = to_string(conversation["title"] || "")

    if String.contains?(String.downcase(title), q) do
      [
        %{
          "conversation_id" => conversation["conversation_id"],
          "conversation_kind" => conversation["kind"],
          "title" => title,
          "role" => "conversation",
          "created_at" => conversation["updated_at"] || conversation["created_at"] || 0,
          "updated_at" => conversation["updated_at"] || conversation["created_at"] || 0,
          "snippet" => snippet(title, q),
          "score" => 0,
          "source" => "live"
        }
      ]
    else
      []
    end
  end

  defp message_hits(conversation, message, q) do
    text = ConversationMessage.visible_text(message)

    if text != "" and String.contains?(String.downcase(text), q) do
      [
        %{
          "conversation_id" => conversation["conversation_id"],
          "conversation_kind" => conversation["kind"],
          "title" => conversation["title"] || "",
          "message_id" => message["message_id"],
          "role" => message["role_label"] || message["actor_type"] || "message",
          "created_at" => message["created_at"] || conversation["updated_at"] || 0,
          "updated_at" => conversation["updated_at"] || 0,
          "snippet" => snippet(text, q),
          "score" => 1,
          "source" => "live"
        }
      ]
    else
      []
    end
  end

  defp snippet(content, query) do
    case :binary.match(String.downcase(content), query) do
      {index, length} ->
        character_index = content |> String.downcase() |> binary_part(0, index) |> String.length()
        character_length = query |> binary_part(0, length) |> String.length()
        start = max(character_index - 80, 0)
        stop = min(character_index + character_length + 80, String.length(content))

        String.slice(content, start, character_index - start) <>
          "«" <>
          String.slice(content, character_index, character_length) <>
          "»" <>
          String.slice(
            content,
            character_index + character_length,
            stop - character_index - character_length
          )

      :nomatch ->
        String.slice(content, 0, 160)
    end
  end

  defp search_sort_key(hit),
    do: {hit["score"] || 0, hit["created_at"] || 0, hit["conversation_id"] || ""}

  # Validation and projection helpers.

  defp project_conversation(conversation),
    do:
      conversation
      |> SalixIM.TaskArchive.project()
      |> SalixIM.TaskLatestText.put()
      |> Map.drop(@internal_conversation_fields)

  defp conversation_tail_seq(conversation),
    do: conversation["message_tail_seq"] || conversation["message_count"] || 0

  defp conversation_head_seq(conversation),
    do:
      conversation["message_head_seq"] ||
        if(conversation_tail_seq(conversation) > 0, do: 1, else: 0)

  defp search_query(query) do
    case query |> to_string() |> String.trim() do
      "" -> {:error, {:bad_request, "q is required"}}
      query -> {:ok, String.downcase(query)}
    end
  end

  defp keyword_terms(query) do
    terms =
      query
      |> to_string()
      |> String.downcase()
      |> String.split(~r/[^\p{L}\p{N}_-]+/u, trim: true)
      |> Enum.uniq()
      |> Enum.take(16)

    if terms == [], do: {:error, {:bad_request, "q is required"}}, else: {:ok, terms}
  end

  defp task_search_query(query) do
    query = to_string(query)

    case SearchDocumentEnvelope.query(query) do
      {:ok, query_envelope} ->
        {:ok, query_envelope.raw}

      {:error, :required} ->
        {:error, {:bad_request, "q is required"}}

      {:error, :null} ->
        {:error, {:bad_request, "q contains an unsupported null character"}}

      {:error, :too_short} ->
        {:error, {:bad_request, "q must contain at least 1 character"}}

      {:error, :too_long} ->
        {:error, {:bad_request, "q must contain at most 128 characters"}}

      {:error, :invalid} ->
        {:error, {:bad_request, "invalid q"}}
    end
  end

  defp task_search_options(opts) when is_list(opts) do
    with true <- Keyword.keys(opts) -- [:limit, :kind, :conversation_id] == [],
         {:ok, limit} <- task_search_limit(opts[:limit]),
         true <- opts[:kind] in [nil, "agent_task"],
         :ok <-
           validate_optional_id(
             opts[:conversation_id],
             "conversation_id",
             &Ids.valid_conversation_id?/1
           ) do
      {:ok, [limit: limit] |> maybe_put_option(:conversation_id, opts[:conversation_id])}
    else
      false -> {:error, {:bad_request, "invalid search parameters"}}
      {:error, _reason} = error -> error
    end
  end

  defp task_search_options(_opts), do: {:error, {:bad_request, "invalid search parameters"}}

  defp task_search_limit(value) when value in [nil, ""], do: {:ok, 20}

  defp task_search_limit(value) do
    case Integer.parse(to_string(value)) do
      {limit, ""} when limit in 1..50 -> {:ok, limit}
      _other -> {:error, {:bad_request, "limit must be between 1 and 50"}}
    end
  end

  defp maybe_put_option(opts, _key, value) when value in [nil, ""], do: opts
  defp maybe_put_option(opts, key, value), do: Keyword.put(opts, key, value)

  defp search_limit(opts), do: clamp_limit(opts[:limit], 20, 100)

  defp strict_limit(value) when value in [nil, ""], do: {:ok, @default_limit}

  defp strict_limit(value) do
    case Integer.parse(to_string(value)) do
      {limit, ""} when limit > 0 and limit <= @max_limit ->
        {:ok, limit}

      {limit, ""} when limit > @max_limit ->
        {:error, {:bad_request, "limit must be <= #{@max_limit}"}}

      _ ->
        {:error, {:bad_request, "invalid limit"}}
    end
  end

  defp strict_conversation_kind(value) when value in [nil, ""], do: {:ok, nil}

  defp strict_conversation_kind(value) when value in ["user_chat", "agent_task"],
    do: {:ok, value}

  defp strict_conversation_kind(_value),
    do: {:error, {:bad_request, "invalid conversation kind"}}

  defp strict_boolean_opt(nil, _name), do: {:ok, false}
  defp strict_boolean_opt(value, _name) when is_boolean(value), do: {:ok, value}

  defp strict_boolean_opt(_value, name),
    do: {:error, {:bad_request, "invalid " <> name}}

  defp optional_limit(value) when value in [nil, ""], do: {:ok, nil}
  defp optional_limit(value), do: strict_limit(value)

  defp clamp_limit(nil, default, _max), do: default

  defp clamp_limit(value, default, max) do
    case Integer.parse(to_string(value)) do
      {limit, ""} when limit > 0 -> min(limit, max)
      _ -> default
    end
  end

  defp validate_optional_seq(nil), do: :ok
  defp validate_optional_seq(seq) when is_integer(seq) and seq >= 0, do: :ok

  defp validate_optional_seq(_seq),
    do: {:error, {:bad_request, "after_seq must be a non-negative integer"}}

  defp validate_optional_id(value, _field, _validator) when value in [nil, ""], do: :ok

  defp validate_optional_id(value, field, validator),
    do: require_id(trim(value), field, validator)

  defp require_id(value, field, validator) do
    cond do
      trim(value) == "" -> {:error, {:bad_request, field <> " is required"}}
      validator.(trim(value)) -> :ok
      true -> {:error, {:bad_request, "invalid " <> field}}
    end
  end

  defp valid_participant?(%{"participant_id" => participant_id}),
    do: Ids.valid_participant_id?(participant_id)

  defp valid_participant?(_participant), do: false

  defp encode_conversation_cursor(conversation) do
    %{
      "updated_at" => SalixIM.TaskArchive.list_timestamp(conversation),
      "conversation_id" => conversation["conversation_id"] || ""
    }
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp decode_conversation_cursor(value) when value in [nil, ""], do: {:ok, nil}

  defp decode_conversation_cursor(value) do
    with {:ok, json} <- Base.url_decode64(to_string(value), padding: false),
         {:ok, %{"updated_at" => updated_at, "conversation_id" => conversation_id}}
         when is_integer(updated_at) and is_binary(conversation_id) <- Jason.decode(json) do
      {:ok, {updated_at, conversation_id}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp encode_participant_cursor(key), do: Base.url_encode64(key, padding: false)
  defp decode_participant_cursor(value) when value in [nil, ""], do: {:ok, ""}

  defp decode_participant_cursor(value) do
    case Base.url_decode64(to_string(value), padding: false) do
      {:ok, key} -> {:ok, key}
      :error -> {:error, :invalid_cursor}
    end
  end

  defp put_optional(map, _key, value) when value in [nil, ""], do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp strip_empty(map),
    do:
      Map.new(map, fn pair -> pair end)
      |> Map.reject(fn {_key, value} -> value in [nil, "", %{}] end)

  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()
end
