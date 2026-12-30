defmodule SalixIM.ConversationServer do
  @moduledoc """
  Routes validated commands to the exact conversation or group owner.

  The owner-serialized Task-thread Participant delivery-fence command is
  modeled in `tla/salix/SlackTaskThreadDeliveryFence.tla`.
  """

  require SystemsRuntime.Proc, as: Proc

  alias SalixIM.{ConversationCreateRequests, SourceRefProtection}
  alias SalixStore.{Crypto, Ids}

  @owner_call_timeout_ms 30_000
  @generated_id_retries 8
  @conversation_kinds ~w(agent_task user_chat)
  @generic_create_trusted_atom_fields ~w(
    task_materialization
    task_worker_agent_id
    archived_from_status
    archived_at
    preallocated_identity
    preallocated_participants
    storage_migration
    messages
    mark_participants_delivered
    advance_participant_delivery_cursors
  )a
  @generic_create_trusted_fields Enum.map(@generic_create_trusted_atom_fields, &Atom.to_string/1)

  @doc false
  def authorize_source_reply(group_id, conversation_id, agent_id, scope),
    do: call(group_id, conversation_id, {:authorize_source_reply, agent_id, scope})

  @doc false
  def agent_source_snapshot(group_id, conversation_id, participant_id),
    do: call(group_id, conversation_id, {:agent_source_snapshot, participant_id})

  def recover_log(group_id, conversation_id, target),
    do: call(group_id, conversation_id, {:recover_log, target})

  def list_group_activity_tasks(group_id),
    do: SalixIM.Conversations.list_group_activity_tasks(group_id)

  def create_group_conversation(group_id, attrs) when is_map(attrs) do
    with :ok <- SalixIM.TaskArchive.ordinary_update(%{}, attrs),
         :ok <- validate_create_conversation_kind(attrs),
         :ok <- reject_caller_identity(attrs, "conversation_id"),
         :ok <- SourceRefProtection.validate_create(attrs["source_refs"] || attrs[:source_refs]) do
      attrs = sanitize_generic_create_attrs(attrs)

      create_with_owner_id(group_id, attrs, attrs, fn conversation_id, reserved? ->
        create_attrs = Map.put(attrs, "conversation_id", conversation_id)

        create_attrs =
          if reserved?,
            do: Map.put(create_attrs, "preallocated_identity", true),
            else: create_attrs

        {:create_group_conversation, create_attrs}
      end)
    end
  end

  def create_group_conversation_with_id(group_id, conversation_id, attrs) when is_map(attrs) do
    with :ok <- SalixIM.TaskArchive.ordinary_update(%{}, attrs),
         :ok <- validate_create_conversation_kind(attrs),
         {:ok, conversation_id} <- require_conversation_id(conversation_id),
         :ok <- SourceRefProtection.validate_create(attrs["source_refs"] || attrs[:source_refs]) do
      call(
        group_id,
        conversation_id,
        {:create_group_conversation,
         attrs
         |> sanitize_generic_create_attrs()
         |> Map.put("conversation_id", conversation_id)}
      )
    end
  end

  def update_group_conversation(group_id, conversation_id, attrs) when is_map(attrs) do
    with :ok <- validate_update_conversation_kind(attrs) do
      call(group_id, conversation_id, {:update_group_conversation, attrs})
    end
  end

  @doc false
  def get_dynamic_title_context(group_id, conversation_id) do
    call(group_id, conversation_id, :get_dynamic_title_context)
  end

  @doc false
  def record_dynamic_title_attempt(group_id, conversation_id, last_seq)
      when is_integer(last_seq) and last_seq >= 0 do
    call(group_id, conversation_id, {:record_dynamic_title_attempt, last_seq})
  end

  def finish_meeting_plan(group_id, conversation_id, plan_id, status)
      when is_binary(plan_id) and status in ~w(completed failed cancelled),
      do: call(group_id, conversation_id, {:finish_meeting_plan, plan_id, status})

  def link_task_mail(group_id, conversation_id, router_id, ref) when is_map(ref),
    do: call(group_id, conversation_id, {:link_task_mail, router_id, ref})

  def deliver_task_mail_followup(group_id, conversation_id, router_id, ref, request_id),
    do: call(group_id, conversation_id, {:deliver_task_mail_followup, router_id, ref, request_id})

  # Task labels are changed by the Conversation owner, never by the catalog store.
  def add_task_labels(group_id, conversation_id, label_ids),
    do: call(group_id, conversation_id, {:add_task_labels, label_ids})

  def apply_task_label_proposal(
        group_id,
        conversation_id,
        proposal_id,
        label_ids,
        expected_revision,
        mode
      ),
      do:
        call(
          group_id,
          conversation_id,
          {:apply_task_label_proposal, proposal_id, label_ids, expected_revision, mode}
        )

  def set_task_archived(group_id, conversation_id, action, version)
      when action in [:archive, :unarchive] and is_integer(version) and version > 0,
      do: call(group_id, conversation_id, {:set_task_archived, action, version})

  def set_task_archived(_, _, _, _),
    do: {:error, {:bad_request, "expected_updated_at must be a positive integer"}}

  def set_task_status(group_id, conversation_id, status, version, user_id)
      when is_integer(version) and version > 0 and is_binary(user_id) and user_id != "",
      do: call(group_id, conversation_id, {:set_task_status, status, version, user_id})

  def set_task_status(_group_id, _conversation_id, _status, _version, _user_id),
    do: {:error, {:bad_request, "expected_updated_at must be a positive integer"}}

  def append_quick_cua_turn(group_id, task_id, router_id, attrs),
    do: call(group_id, task_id, {:append_quick_cua_turn, router_id, attrs})

  def close_quick_cua_task(group_id, task_id), do: call(group_id, task_id, :close_quick_cua_task)

  @doc false
  def cancel_quick_cua_if_active(group_id, conversation_id)
      when is_binary(group_id) and group_id != "" and is_binary(conversation_id) and
             conversation_id != "",
      do: call(group_id, conversation_id, :cancel_quick_cua_if_active)

  def cancel_quick_cua_if_active(_group_id, _conversation_id),
    do: {:error, :invalid_conversation}

  @doc """
  Records where a Task runs now and its Worker participant as it is from now
  on, and writes the Worker its `notice` (`SalixIM.TaskRun`): `run` carries
  `runs_on` (nil inside Salix), `worker` (the participant's agent_id,
  role_label, state, notification_filter and payload) and `notice` (a system
  Message's attrs). The Task record, or why not.
  """
  def switch_task_run(
        group_id,
        conversation_id,
        %{"worker" => %{}, "notice" => %{}} = run
      ),
      do: call(group_id, conversation_id, {:switch_task_run, run})

  def accept_task_review(group_id, conversation_id, review_version)
      when is_integer(review_version) and review_version > 0,
      do: call(group_id, conversation_id, {:accept_task_review, review_version})

  def accept_task_review(_group_id, _conversation_id, _review_version),
    do: {:error, {:bad_request, "review_version must be a positive integer"}}

  def delete_group_conversation(group_id, conversation_id),
    do: call(group_id, conversation_id, :delete_group_conversation)

  def append_group_conversation_message(group_id, conversation_id, attrs) when is_map(attrs),
    do: call(group_id, conversation_id, {:append_group_conversation_message, attrs})

  def append_provider_input(
        group_id,
        conversation_id,
        participant_id,
        source_id,
        payload,
        metadata
      ),
      do:
        call(
          group_id,
          conversation_id,
          {:append_provider_input, participant_id, source_id, payload, metadata}
        )

  def redeliver_group_conversation_agent_message(group_id, conversation_id, attrs)
      when is_map(attrs) do
    request_id = trim(attrs["request_id"])

    with :ok <- require_nonblank(request_id, "request_id") do
      call(
        group_id,
        conversation_id,
        {:redeliver_group_conversation_agent_message, Map.put(attrs, "request_id", request_id)}
      )
    end
  end

  # Product state that clients render beside an earlier Message, such as the
  # current status of a card. Hidden from Agents and from clients that do not
  # know the event type. Setup cards use the highest offer revision, not the
  # latest Message sequence, because an older publisher may finish later.
  # `collaboration.member_changed`: a member of a Task together left it or
  # was taken out, shown to its people as a line in the Task.
  @product_event_types ~w(device_setup_offer.updated collaboration.member_changed)

  def append_product_event(group_id, conversation_id, event_type, data, idempotency_key)
      when event_type in @product_event_types and is_map(data) and is_binary(idempotency_key) and
             idempotency_key != "",
      do:
        call(
          group_id,
          conversation_id,
          {:append_product_event, event_type, data, idempotency_key}
        )

  def append_product_event(_group_id, _conversation_id, _event_type, _data, _key),
    do: {:error, {:bad_request, "unsupported product event"}}

  def append_platform_message(
        group_id,
        conversation_id,
        presentation,
        idempotency_key,
        reply_source \\ nil
      ),
      do:
        call(
          group_id,
          conversation_id,
          {:append_platform_message, presentation, idempotency_key, reply_source}
        )

  def ensure_group_conversation_provider_participant(group_id, conversation_id, attrs)
      when is_map(attrs),
      do:
        call(
          group_id,
          conversation_id,
          {:ensure_group_conversation_provider_participant, attrs}
        )

  def ensure_group_conversation_provider_participant_incarnation(
        group_id,
        conversation_id,
        attrs,
        contract
      )
      when is_map(attrs) and is_map(contract),
      do:
        call(
          group_id,
          conversation_id,
          {:ensure_group_conversation_provider_participant_incarnation, attrs, contract}
        )

  def ensure_group_conversation_user_participant(group_id, conversation_id, attrs)
      when is_map(attrs),
      do:
        call(
          group_id,
          conversation_id,
          {:ensure_group_conversation_user_participant, attrs}
        )

  def ensure_group_conversation_agent_participant(group_id, conversation_id, attrs)
      when is_map(attrs),
      do:
        call(
          group_id,
          conversation_id,
          {:ensure_group_conversation_agent_participant, attrs}
        )

  def ensure_group_conversation_agent_participant_with_status(group_id, conversation_id, attrs)
      when is_map(attrs),
      do:
        call(
          group_id,
          conversation_id,
          {:ensure_group_conversation_agent_participant_with_status, attrs}
        )

  def remember_router_read_hint(group_id, agent_id),
    do: call_group(group_id, {:router_read_hint, agent_id})

  def resident_group_conversation(group_id, conversation_id),
    do: call(group_id, conversation_id, :conversation_snapshot)

  # A bounded read of the owner's membership projection; no reconciliation writes.
  def match_group_conversation_participants(group_id, conversation_id, desired, selector)
      when is_list(desired) and length(desired) <= 2 and is_map(selector),
      do: call(group_id, conversation_id, {:match_participants, desired, selector})

  def reconcile_group_conversation_agent_participants(group_id, conversation_id, attrs)
      when is_map(attrs),
      do:
        call(
          group_id,
          conversation_id,
          {:reconcile_group_conversation_agent_participants, attrs}
        )

  def reconcile_group_conversation_provider_participants(group_id, conversation_id, attrs)
      when is_map(attrs),
      do:
        call(
          group_id,
          conversation_id,
          {:reconcile_group_conversation_provider_participants, attrs}
        )

  def deactivate_group_conversation_participant(group_id, conversation_id, participant_id) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:deactivate_group_conversation_participant, participant_id}
      )
    end
  end

  def deactivate_group_conversation_participant_if_payload(
        group_id,
        conversation_id,
        participant_id,
        expected_payload
      )
      when is_map(expected_payload) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:deactivate_group_conversation_participant_if_payload, participant_id, expected_payload}
      )
    end
  end

  def mark_task_participant_bound(group_id, conversation_id, participant_id, bound_session \\ nil) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:mark_task_participant_bound, participant_id, bound_session}
      )
    end
  end

  def mark_task_participant_bound_pending(
        group_id,
        conversation_id,
        participant_id,
        candidate_token
      ) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:mark_task_participant_bound_pending, participant_id, candidate_token}
      )
    end
  end

  def commit_task_participant_bound_token(
        group_id,
        conversation_id,
        participant_id,
        expected_candidate_token,
        committed_token
      ) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:commit_task_participant_bound_token, participant_id, expected_candidate_token,
         committed_token}
      )
    end
  end

  def reconcile_task_participant_bound_token(
        group_id,
        conversation_id,
        participant_id,
        expected_candidate_token,
        committed_token
      ) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:reconcile_task_participant_bound_token, participant_id, expected_candidate_token,
         committed_token}
      )
    end
  end

  def clear_uncommitted_task_participant_bound(
        group_id,
        conversation_id,
        participant_id,
        expected_candidate_token
      ) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:clear_uncommitted_task_participant_bound, participant_id, expected_candidate_token}
      )
    end
  end

  def bind_task_participant_session(group_id, conversation_id, participant_id, join_fun)
      when is_function(join_fun, 0) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:bind_task_participant_session, participant_id, join_fun}
      )
    end
  end

  def reserve_task_participant_session(group_id, conversation_id, participant_id, reserve_fun)
      when is_function(reserve_fun, 0) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:reserve_task_participant_session, participant_id, reserve_fun}
      )
    end
  end

  def deactivate_unbound_task_participant(
        group_id,
        conversation_id,
        participant_id,
        expected_stale_session \\ nil,
        verify_unbound_fun \\ nil
      ) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:deactivate_unbound_task_participant, participant_id, expected_stale_session,
         verify_unbound_fun}
      )
    end
  end

  @doc false
  def fence_group_conversation_provider_participant_incarnation(
        group_id,
        conversation_id,
        participant_id,
        expected_payload,
        fence_token
      )
      when is_map(expected_payload) do
    with {:ok, participant_id} <- require_participant_id(participant_id),
         :ok <- require_nonblank(trim(fence_token), "fence_token") do
      call(
        group_id,
        conversation_id,
        {:fence_group_conversation_provider_participant_incarnation, participant_id,
         expected_payload, trim(fence_token)}
      )
    end
  end

  # The cold no-recovery-wake edge and participant tombstone ordering are
  # modeled by ParticipantDelivery.ColdDeleteSpec; keep this entrypoint and
  # tla/salix/ParticipantDelivery.tla in sync.
  def delete_group_conversation_provider_participant(group_id, conversation_id, participant_id) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:delete_group_conversation_provider_participant, participant_id},
        wake_on_recovery: false
      )
    end
  end

  def reserve_group_conversation_message(group_id, conversation_id, attrs) when is_map(attrs),
    do: call(group_id, conversation_id, {:reserve_group_conversation_message, attrs})

  def seed_group_conversation_transcript(group_id, conversation_id, attrs) when is_map(attrs),
    do:
      call(
        group_id,
        conversation_id,
        {:seed_group_conversation_transcript, attrs}
      )

  def import_legacy_group_conversation_delivery(
        group_id,
        conversation_id,
        participant_id,
        facts
      )
      when is_map(facts),
      do:
        call(
          group_id,
          conversation_id,
          {:import_legacy_group_conversation_delivery, participant_id, facts}
        )

  def migrate_legacy_group_conversation_delivery_participant_fields(
        group_id,
        conversation_id,
        participant_id,
        delivery_id
      ),
      do:
        call(
          group_id,
          conversation_id,
          {:migrate_legacy_group_conversation_delivery_participant_fields, participant_id,
           delivery_id}
        )

  @doc false
  def retire_task_graph(group_id, conversation_id),
    do: call(group_id, conversation_id, :retire_task_graph)

  def migrate_legacy_task_status(group_id, conversation_id),
    do: call(group_id, conversation_id, :migrate_legacy_task_status)

  @doc false
  def backfill_message_threads(group_id, conversation_id, after_seq \\ 0),
    do:
      call(group_id, conversation_id, {:backfill_message_threads, after_seq},
        wake_on_recovery: false
      )

  @doc false
  def backfill_thread_projection(group_id, conversation_id, after_seq \\ 0, batch_size \\ 100),
    do:
      call(group_id, conversation_id, {:backfill_thread_projection, after_seq, batch_size},
        wake_on_recovery: false
      )

  @doc false
  def hydrate_cold_thread_roots(group_id, conversation_id, limit \\ 20),
    do:
      SalixIM.ConversationThreads.hydrate_cold_roots(
        SalixIM.ConversationPGStore.new(group_id, conversation_id),
        limit
      )

  @doc false
  def archive_messages(group_id, conversation_id, limit \\ 1_000),
    do: call(group_id, conversation_id, {:archive_messages, limit}, wake_on_recovery: false)

  @doc false
  def cleanup_archive_bodies(group_id, conversation_id, limit \\ 1_000),
    do: call(group_id, conversation_id, {:cleanup_archive_bodies, limit}, wake_on_recovery: false)

  @doc false
  def migrate_participant_notification_filter(group_id, conversation_id, participant_id),
    do:
      call(
        group_id,
        conversation_id,
        {:migrate_participant_notification_filter, participant_id}
      )

  def finish_seed_group_conversation(group_id, conversation_id),
    do: call(group_id, conversation_id, :finish_seed_group_conversation)

  def append_group_conversation_agent_message(group_id, conversation_id, agent_id, attrs)
      when is_map(attrs) do
    with {:ok, group_id} <- require_group_id(group_id),
         {:ok, conversation_id} <- require_conversation_id(conversation_id),
         {:ok, pid} <-
           SalixIM.SendTiming.measure("im_send_placement", fn ->
             SalixIM.ConversationPlacement.ensure_started(group_id, conversation_id, [])
           end) do
      SalixIM.SendTiming.measure("im_send_call", fn ->
        call_owner(pid, group_id, conversation_id, SalixIM.SendTiming.envelope(agent_id, attrs))
      end)
    end
  end

  def send_provider_participant_message(group_id, conversation_id, participant_id, attrs)
      when is_map(attrs) do
    send_provider_participant_message(group_id, conversation_id, participant_id, attrs, [])
  end

  def send_provider_participant_message(
        group_id,
        conversation_id,
        participant_id,
        attrs,
        opts
      ) do
    with {:ok, participant_id} <- require_participant_id(participant_id),
         {:ok, attrs} <- SalixIM.ParticipantNotificationInput.validate(attrs) do
      call(
        group_id,
        conversation_id,
        {:send_provider_participant_message, participant_id, attrs, opts}
      )
    end
  end

  def accept_slack_task_card_event(group_id, conversation_id, participant_id, event)
      when is_map(event) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:accept_slack_task_card_event, participant_id, event}
      )
    end
  end

  # Older owners reject the missing top-level key before reserving a check.
  def mail_interaction(group, home, owner, agent, command) do
    check =
      match?(
        %{"automatic" => true, "action" => "present", "request_id" => "check:" <> _},
        command
      )

    request = if check, do: %{internal_check: command}, else: command
    call(group, home, {:mail_interaction, owner, agent, request})
  end

  def probe_check({group, home, owner, agent}, key, obs, id) do
    command = %{"key" => key, "message_id" => obs, "request_id" => id}
    mail_interaction(group, home, owner, agent, %{internal_check: command, recovery: :probe})
  end

  def reconcile_pending_present({group, home, owner, agent}, entry, mode) do
    mail_interaction(group, home, owner, agent, %{internal_check_entry: entry, mode: mode})
  end

  @doc """
  Atomically marks a matching active automatic Home matter handled when its owner
  dismisses its card.

  Dispatches over the existing `:mail_interaction` actor tuple with an un-JSON-able
  atom marker and no `generation` so older actors during a rolling deploy return a
  clean rejection instead of crashing on an unknown command; those rejections are
  mapped to a retryable `:owner_unreachable` error so the caller can retry safely.
  """
  def dismiss_mail_interaction_for_question(
        group_id,
        conversation_id,
        owner_id,
        key,
        question_message_id,
        dismiss_kind,
        request_id,
        agent_id \\ nil,
        opts \\ []
      ) do
    command =
      %{
        :internal_question_dismiss => true,
        "action" => "dismiss_for_question",
        "key" => key,
        "question_message_id" => question_message_id,
        "dismiss_kind" => dismiss_kind,
        "request_id" => request_id
      }
      |> then(fn map ->
        case Keyword.get(opts, :scope) do
          %{} = scope -> Map.put(map, "scope", scope)
          _ -> map
        end
      end)
      |> then(fn map ->
        case Keyword.get(opts, :locale) do
          loc when is_binary(loc) and loc != "" -> Map.put(map, "locale", loc)
          _ -> map
        end
      end)

    case call(group_id, conversation_id, {:mail_interaction, owner_id, agent_id, command}) do
      {:error, reason}
      when reason in [
             :mail_source_changed,
             :invalid_mail_source,
             :mail_request_conflict,
             :mail_operation_pending,
             :mail_source_not_found,
             :mail_owner_mismatch
           ] ->
        {:error,
         {:owner_unreachable, group_id <> ":" <> conversation_id, :unsupported_mail_dismiss}}

      other ->
        other
    end
  end

  @doc "Applies one desktop T/R proposal command to the owner's Home matter."
  def mail_tr(group_id, conversation_id, owner_id, command) when is_map(command),
    do: call(group_id, conversation_id, {:mail_tr, owner_id, command})

  def configure_proactive(group_id, conversation_id, owner_id, enabled, request_id),
    do: call(group_id, conversation_id, {:configure_proactive, owner_id, enabled, request_id})

  def configure_proactive_scope_rule(
        group_id,
        conversation_id,
        owner_id,
        scope_key,
        mode,
        label,
        request_id,
        opts \\ []
      ) do
    call(
      group_id,
      conversation_id,
      {:configure_proactive_scope_rule, owner_id, scope_key, mode, label, request_id, opts}
    )
  end

  def configure_proactive_quiet_window(group_id, conversation_id, owner_id, params)
      when is_map(params) do
    command = %{
      :internal_quiet_window => true,
      "action" => "configure_quiet_window",
      "params" => params
    }

    call(group_id, conversation_id, {:mail_interaction, owner_id, nil, command})
  end

  def record_proactive_interaction_receipt(group_id, conversation_id, owner_id, params)
      when is_map(params) do
    command = %{
      :internal_interaction_receipt => true,
      "action" => "record_interaction_receipt",
      "params" => params
    }

    call(group_id, conversation_id, {:mail_interaction, owner_id, nil, command})
  end

  def desktop_meeting(group_id, conversation_id, owner_id, command, message \\ nil),
    do: call(group_id, conversation_id, {:desktop_meeting, owner_id, command, message})

  def fail_desktop_meeting_delivery(group_id, conversation_id, message, reason),
    do: call(group_id, conversation_id, {:fail_desktop_meeting_delivery, message, reason})

  def reserve_task_conversation_id(group_id, delegator_agent_id, target_agent_id, attrs)
      when is_map(attrs) do
    with {:ok, conversation_id, _attrs} <-
           reserve_task_conversation(group_id, delegator_agent_id, target_agent_id, attrs),
         do: {:ok, conversation_id}
  end

  @doc "Reserve a Task and recover the winning automatic placement before an invitation."
  def reserve_task_conversation(group_id, delegator_agent_id, target_agent_id, attrs)
      when is_map(attrs) do
    with :ok <- reject_caller_identity(attrs, "conversation_id") do
      reservation =
        attrs
        |> Map.put("delegator_agent_id", delegator_agent_id)
        |> Map.put("target_agent_id", target_agent_id)

      case trim(attrs["client_request_id"] || attrs[:client_request_id]) do
        "" ->
          with {:ok, id} <- reserve_generated_conversation_id(group_id, @generated_id_retries),
               do: {:ok, id, attrs}

        request_id ->
          with {:ok, binding} <-
                 ensure_conversation_create_request(group_id, request_id, reservation) do
            pinned =
              if attrs["automatic_task_place"] == true,
                do: Map.merge(attrs, binding["task_placement"] || %{}),
                else: attrs

            {:ok, binding["conversation_id"], pinned}
          end
      end
    end
  end

  @doc """
  Reads one existing Task request binding and its canonical Conversation.

  No reservation, creation or repair occurs here. A durable reservation alone
  is not evidence that a Task exists. Callers own project/group read authority.
  This uses the same primary key as reservation, with no second index or state.
  """
  def lookup_task_create_request(group_id, request_identity)
      when is_binary(request_identity) and byte_size(request_identity) in 1..512 do
    lookup_create_request(group_id, request_identity, &lookup_reserved_task/2)
  end

  def lookup_task_create_request(_group_id, _request_identity),
    do: {:error, :invalid_conversation_create_request}

  @doc "Read the bound Swarm Task identity only. This path never creates a Task or reads its messages."
  def lookup_swarm_request_task_conversation(group_id, "srq_" <> _ = id)
      when byte_size(id) in 5..64 do
    lookup_create_request(group_id, "swarm-request:" <> id, fn group, conversation ->
      lookup_reserved_swarm_task(group, conversation, id)
    end)
  end

  def lookup_swarm_request_task_conversation(_group_id, _request_id),
    do: {:error, :invalid_conversation_create_request}

  defp lookup_create_request(group_id, request_identity, lookup) do
    with {:ok, group_id} <- require_group_id(group_id),
         {:ok, _group} <- SalixIM.GroupDirectory.get_group(group_id) do
      case ConversationCreateRequests.read(group_id, request_identity) do
        {:ok,
         %{
           "group_id" => ^group_id,
           "request_identity" => ^request_identity,
           "conversation_id" => conversation_id
         }} ->
          lookup.(group_id, conversation_id)

        {:error, :not_found} ->
          {:ok, %{"disposition" => "not_created"}}

        {:error, _reason} = error ->
          error

        _invalid ->
          {:error, :invalid_conversation_create_request}
      end
    end
  end

  defp lookup_reserved_swarm_task(group_id, conversation_id, id) do
    if Ids.valid_conversation_id?(conversation_id) do
      case SalixIM.ConversationPGStore.read(
             SalixIM.ConversationPGStore.new(group_id, conversation_id)
           ) do
        {:ok, %{"kind" => "agent_task", "source_refs" => %{"task_request_id" => ^id}}, _revision} ->
          {:ok, %{"disposition" => "created", "conversation_id" => conversation_id}}

        {:error, :not_found} ->
          {:ok, %{"disposition" => "reserved_task_unavailable"}}

        {:error, _reason} = error ->
          error

        _ ->
          {:error, :invalid_conversation_create_request}
      end
    else
      {:error, :invalid_conversation_create_request}
    end
  end

  @doc "The automatic target already reserved by this exact creation request, if any."
  def task_request_placement(group_id, request_identity)
      when is_binary(request_identity) and request_identity != "" do
    case ConversationCreateRequests.read(group_id, request_identity) do
      {:ok, %{"group_id" => ^group_id, "request_identity" => ^request_identity} = binding} ->
        {:ok, binding["task_placement"]}

      {:error, :not_found} ->
        {:ok, nil}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_conversation_create_request}
    end
  end

  def task_request_placement(_, _), do: {:ok, nil}

  defp lookup_reserved_task(group_id, conversation_id) do
    if Ids.valid_conversation_id?(conversation_id) do
      case SalixIM.Conversations.get_group_conversation(group_id, conversation_id) do
        {:ok, %{"kind" => "agent_task", "conversation_id" => ^conversation_id}} ->
          {:ok, %{"disposition" => "created", "conversation_id" => conversation_id}}

        {:error, :not_found} ->
          # Absence also covers a deleted Task. Do not claim it never existed.
          {:ok, %{"disposition" => "reserved_task_unavailable"}}

        {:error, _reason} = error ->
          error

        _invalid ->
          {:error, :invalid_conversation_create_request}
      end
    else
      {:error, :invalid_conversation_create_request}
    end
  end

  @doc false
  def create_task(group_id, conversation_id, spec) when is_map(spec),
    do: call(group_id, conversation_id, {:create_task, spec})

  def notify_task_schedule(group_id, conversation_id, schedule_id, scheduled_for_ms, opts \\ [])
      when is_binary(schedule_id) and is_integer(scheduled_for_ms),
      do:
        call(
          group_id,
          conversation_id,
          {:notify_task_schedule, schedule_id, scheduled_for_ms, opts}
        )

  @doc """
  A wake or lifecycle notice of the Task's Background Loop
  (`SalixIM.TaskLoop`), appended as private input to its Worker.
  """
  def task_loop_wake(group_id, conversation_id, loop, payload, source_id) do
    budget_ms = SystemsRuntime.get_env(:salix_im, :reflection_wake_budget_ms, 25_000)
    deadline_ms = SystemsClock.system_time(:millisecond) + budget_ms
    loop = if is_map(loop), do: Map.put_new(loop, "wake_deadline_ms", deadline_ms), else: loop
    call(group_id, conversation_id, {:task_loop_wake, loop, payload, source_id})
  end

  @doc """
  The Task's Worker `agent_id` in `session_id` settled the Loop wakes
  `source_ids` with `end_turn(outcome: "done", no_reply: true)`
  (`SalixIM.TaskWorkerWatch`). `{:ok, seq}` with the latest settled wake's
  `seq`, or an error when a source is no run wake of this Task given to that
  Worker. A Conversation API request: an owner from before it refuses it as
  from an unknown caller, without failing.
  """
  def task_loop_quiet(group_id, conversation_id, agent_id, session_id, source_ids),
    do:
      call(
        group_id,
        conversation_id,
        {:conversation_api, {:task_loop_quiet, agent_id, session_id, source_ids}}
      )

  @doc """
  Appends a child Task's report (`SalixIM.ChildTaskReport`) to Task
  `conversation_id`'s active primary Worker as a system Message, delivered
  to it alone and waking it. `attrs` carries `idempotency_key`, so the same
  report appended again is the one already there. `{:ok, :not_reported}`
  when the Task is gone, ended, or has no such Worker.
  """
  def append_child_task_report(group_id, conversation_id, attrs) when is_map(attrs),
    do: call(group_id, conversation_id, {:conversation_api, {:child_task_report, attrs}})

  @doc "The Session of the Task's Worker that the Loop `loop` wakes: the Loop's Agent in the Task."
  def task_loop_worker(group_id, conversation_id, loop),
    do: call(group_id, conversation_id, {:task_loop_worker, loop})

  @doc "Reopen an ended Loop Task with the command for its new Loop request."
  def restart_task_loop(
        group_id,
        conversation_id,
        request,
        command,
        router_id,
        source,
        human_at,
        opts \\ []
      ) do
    message =
      if opts == [] do
        {:restart_task_loop, request, command, router_id, source, human_at}
      else
        {:restart_task_loop, request, command, router_id, source, human_at, opts}
      end

    call(group_id, conversation_id, message)
  end

  @doc "The Task's Loop ended (`fact`: `ended_reason` and the Loop's limits)."
  def task_loop_ended(group_id, conversation_id, loop, fact) when is_map(loop) and is_map(fact),
    do: call(group_id, conversation_id, {:task_loop_ended, loop, fact})

  @doc """
  The sandbox Session of a coding Task ended its turn with Message `seq`
  (`SalixWeb.StationTasks`): an `active` coding Task whose latest Message
  that still is goes into review.
  """
  def coding_turn_ended(group_id, conversation_id, seq) when is_integer(seq) and seq > 0,
    do: call(group_id, conversation_id, {:coding_turn_ended, seq})

  @doc """
  Records `pending_review` on a multi-session coding Task when the primary session
  posts a terminal declaration (`all_done` / `need_help`) without synchronously
  transitioning while `task.post` is still in flight. Nudges `StationTaskWatch`.
  """
  def record_coding_pending_review(group_id, conversation_id, declared_seq)
      when is_integer(declared_seq) and declared_seq > 0,
      do: call(group_id, conversation_id, {:record_coding_pending_review, declared_seq})

  @doc """
  CAS-transitions a multi-session coding Task from `active` to `ready_for_review`
  iff `pending_review.declared_seq == declared_seq`,
  `conversation.membership_revision == membership_revision`, and
  `conversation.message_tail_seq == observed_tail_seq`, clearing `pending_review`
  atomically.
  """
  def coding_turn_ended_multi(
        group_id,
        conversation_id,
        declared_seq,
        observed_tail_seq,
        membership_revision
      )
      when is_integer(declared_seq) and declared_seq > 0 and is_integer(observed_tail_seq) and
             observed_tail_seq >= declared_seq and is_integer(membership_revision) and
             membership_revision >= 0,
      do:
        call(
          group_id,
          conversation_id,
          {:coding_turn_ended_multi, declared_seq, observed_tail_seq, membership_revision}
        )

  def replace_task_schedule(group_id, conversation_id, current, replacement)
      when is_map(current) and is_map(replacement),
      do: call(group_id, conversation_id, {:replace_task_schedule, current, replacement})

  def pin_conversation(group_id, conversation_id, tenant_id),
    do: call_group(group_id, {:pin, conversation_id, tenant_id})

  def unpin_conversation(group_id, conversation_id, tenant_id),
    do: call_group(group_id, {:unpin, conversation_id, tenant_id})

  def import_conversation_pin(group_id, pin) when is_map(pin),
    do: call_group(group_id, {:import_pin, pin})

  def put_task_order(group_id, bucket, conversation_ids, tenant_id)
      when is_binary(bucket) and is_list(conversation_ids),
      do: call_group(group_id, {:put_task_order, bucket, conversation_ids, tenant_id})

  def dismiss_group_conversation_activity_surface(group_id, conversation_id),
    do: call(group_id, conversation_id, :dismiss_group_conversation_activity_surface)

  def subscribe_group_conversation(group_id, conversation_id, subscriber)
      when Proc.is_process(subscriber),
      do: call(group_id, conversation_id, {:subscribe, subscriber})

  def subscribe_group_conversation_list(group_id, kind, subscriber)
      when kind in ["agent_task", "user_chat"] and Proc.is_process(subscriber) do
    with {:ok, group_id} <- require_group_id(group_id),
         {:ok, pid} <- SalixIM.ConversationPlacement.ensure_group_started(group_id) do
      SalixIM.ConversationGroupActor.subscribe_conversation_list(pid, kind, subscriber)
    end
  end

  def subscribe_group_conversation_mutations(group_id, subscriber)
      when Proc.is_process(subscriber) do
    with {:ok, group_id} <- require_group_id(group_id),
         {:ok, pid} <- SalixIM.ConversationPlacement.ensure_group_started(group_id) do
      SalixIM.ConversationGroupActor.subscribe_conversation_mutations(pid, subscriber)
    end
  end

  # Indexed identity lookup; status remains owned by the exact Participant.
  def get_group_conversation_agent_participant_identity(group_id, conversation_id, agent_id),
    do:
      call(
        group_id,
        conversation_id,
        {:conversation_api, {:get_agent_participant_identity, agent_id}}
      )

  def get_group_conversation_primary_worker_identity(group_id, conversation_id, agent_id),
    do:
      call(
        group_id,
        conversation_id,
        {:conversation_api, {:get_primary_worker_identity, agent_id}}
      )

  def get_group_conversation_task_worker_identities(group_id, conversation_id),
    do: call(group_id, conversation_id, {:conversation_api, :get_task_worker_identities})

  def get_group_conversation_participant_by_session(group_id, conversation_id, session_id)
      when is_binary(session_id) and session_id != "",
      do:
        call(
          group_id,
          conversation_id,
          {:conversation_api, {:get_participant_by_session, session_id}}
        )

  def get_group_conversation_participant_by_session(_group_id, _conversation_id, _session_id),
    do: {:error, :not_found}

  def acquire_task_run_switch(group_id, conversation_id),
    do: call(group_id, conversation_id, :acquire_task_run_switch)

  def release_task_run_switch(group_id, conversation_id, token),
    do: call(group_id, conversation_id, {:release_task_run_switch, token})

  def update_group_conversation_metadata_key(group_id, conversation_id, key, value)
      when is_binary(key) and key != "",
      do: call(group_id, conversation_id, {:update_conversation_metadata_key, key, value})

  def mark_task_image_generation(group_id, conversation_id)
      when is_binary(group_id) and group_id != "" and is_binary(conversation_id) and
             conversation_id != "",
      do: call(group_id, conversation_id, :mark_task_image_generation)

  def mark_task_image_generation(_group_id, _conversation_id), do: {:ok, :unchanged}

  # Whether the Agent is the Task's station Worker; nothing else of it.
  def group_conversation_station_worker?(group_id, conversation_id, agent_id),
    do: call(group_id, conversation_id, {:conversation_api, {:station_worker?, agent_id}})

  def get_group_conversation_participant_status(group_id, conversation_id, participant_id) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call_participant_realtime(group_id, conversation_id, participant_id, :get_realtime_status)
    end
  end

  def resolve_worker_memory_target(group_id, conversation_id, participant_id) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(
        group_id,
        conversation_id,
        {:resolve_worker_memory_target, participant_id},
        wake_on_recovery: false
      )
    end
  end

  def subscribe_group_conversation_participant(
        group_id,
        conversation_id,
        participant_id,
        subscriber
      )
      when Proc.is_process(subscriber) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call_participant_realtime(
        group_id,
        conversation_id,
        participant_id,
        {:subscribe_realtime_status, subscriber}
      )
    end
  end

  defp call_participant_realtime(group_id, conversation_id, participant_id, command) do
    with {:ok, pid} <-
           call(group_id, conversation_id, {:participant_realtime_owner, participant_id}) do
      call_external_owner(pid, group_id <> ":" <> conversation_id, command)
    end
  end

  def wake_participant(group_id, conversation_id, participant_id) do
    with {:ok, participant_id} <- require_participant_id(participant_id) do
      call(group_id, conversation_id, {:wake_participant, participant_id})
    end
  end

  defp call_group(group_id, command) do
    with {:ok, group_id} <- require_group_id(group_id),
         {:ok, pid} <- SalixIM.ConversationPlacement.ensure_group_started(group_id) do
      call_group_owner(pid, group_id, command)
    end
  end

  defp sanitize_generic_create_attrs(attrs),
    do: Map.drop(attrs, @generic_create_trusted_fields ++ @generic_create_trusted_atom_fields)

  defp validate_create_conversation_kind(attrs) do
    case attrs["kind"] do
      nil -> :ok
      kind -> validate_conversation_kind(kind)
    end
  end

  defp validate_update_conversation_kind(attrs) do
    if Map.has_key?(attrs, "kind"),
      do: validate_conversation_kind(attrs["kind"]),
      else: :ok
  end

  defp validate_conversation_kind(kind) when is_binary(kind) do
    if String.trim(kind) in @conversation_kinds,
      do: :ok,
      else: {:error, {:bad_request, "invalid conversation kind"}}
  end

  defp validate_conversation_kind(_kind),
    do: {:error, {:bad_request, "invalid conversation kind"}}

  defp call_group_owner(pid, group_id, {:router_read_hint, agent_id}),
    do: call_external_owner(pid, group_id, {:router_read_hint, agent_id})

  defp call_group_owner(pid, group_id, :activity_tasks),
    do: call_external_owner(pid, group_id, :activity_tasks)

  defp call_group_owner(pid, group_id, {:pin, conversation_id, tenant_id}) do
    with {:ok, conversation_id} <- require_conversation_id(conversation_id) do
      call_external_owner(pid, group_id, {:pin, conversation_id, tenant_id})
    end
  end

  defp call_group_owner(pid, group_id, {:unpin, conversation_id, tenant_id}) do
    with {:ok, conversation_id} <- require_conversation_id(conversation_id) do
      call_external_owner(pid, group_id, {:unpin, conversation_id, tenant_id})
    end
  end

  defp call_group_owner(pid, group_id, {:put_task_order, bucket, conversation_ids, tenant_id})
       when is_binary(bucket) and is_list(conversation_ids),
       do:
         call_external_owner(
           pid,
           group_id,
           {:put_task_order, bucket, conversation_ids, tenant_id}
         )

  defp call_group_owner(pid, group_id, {:import_pin, %{"agent_group_id" => group_id} = pin}),
    do: call_external_owner(pid, group_id, {:import_pin, pin})

  defp call_group_owner(_pid, _group_id, {:import_pin, _pin}),
    do: {:error, :invalid_pin}

  defp call(group_id, conversation_id, command), do: call(group_id, conversation_id, command, [])

  defp call(group_id, conversation_id, command, placement_opts) do
    with {:ok, group_id} <- require_group_id(group_id),
         {:ok, conversation_id} <- require_conversation_id(conversation_id),
         {:ok, pid} <-
           SalixIM.ConversationPlacement.ensure_started(
             group_id,
             conversation_id,
             placement_opts
           ) do
      call_owner(pid, group_id, conversation_id, command)
    end
  end

  defp create_with_owner_id(group_id, attrs, reservation_attrs, command) do
    case trim(attrs["client_request_id"] || attrs[:client_request_id]) do
      "" ->
        create_with_generated_id(group_id, command, @generated_id_retries)

      request_identity ->
        create_with_reserved_id(
          group_id,
          request_identity,
          reservation_attrs,
          command,
          @generated_id_retries
        )
    end
  end

  defp create_with_generated_id(_group_id, _command, 0), do: {:error, :id_collision}

  defp create_with_generated_id(group_id, command, attempts) do
    conversation_id = Ids.new_conversation_id()

    case dispatch_owner_command(group_id, conversation_id, command.(conversation_id, false)) do
      {:error, :exists} ->
        create_with_generated_id(group_id, command, attempts - 1)

      {:error, {:participant_id_collision, _}} ->
        create_with_generated_id(group_id, command, attempts - 1)

      result ->
        result
    end
  end

  defp reserve_generated_conversation_id(group_id, _attempts) do
    conversation_id = Ids.new_conversation_id()

    with :ok <- ensure_conversation_id_available(group_id, conversation_id) do
      {:ok, conversation_id}
    end
  end

  defp create_with_reserved_id(group_id, request_identity, attrs, command, _attempts) do
    with {:ok, binding} <- ensure_conversation_create_request(group_id, request_identity, attrs) do
      conversation_id = binding["conversation_id"]
      dispatch_owner_command(group_id, conversation_id, command.(conversation_id, true))
    end
  end

  defp dispatch_owner_command(_group_id, _conversation_id, {:error, _reason} = error), do: error

  defp dispatch_owner_command(group_id, conversation_id, command),
    do: call(group_id, conversation_id, command)

  defp call_owner(
         pid,
         group_id,
         conversation_id,
         {:append_group_conversation_message, _} = command
       ) do
    scope = SalixStore.ReadScope.capture()

    call_external_owner(
      pid,
      group_id <> ":" <> conversation_id,
      {:with_read_scope, scope, command}
    )
  end

  defp call_owner(pid, group_id, conversation_id, command) do
    call_external_owner(pid, group_id <> ":" <> conversation_id, command)
  end

  defp call_external_owner(pid, owner_ref, command) do
    SystemsRuntime.Server.call(pid, command, @owner_call_timeout_ms)
  catch
    :exit, {:timeout, _} ->
      {:error, {:owner_unreachable, owner_ref, :timeout}}

    :exit, reason ->
      {:error, {:owner_unreachable, owner_ref, reason}}
  end

  defp ensure_conversation_create_request(group_id, request_identity, attrs) do
    request_identity = trim(request_identity)
    fingerprint = create_request_fingerprint(attrs)

    candidate = %{
      "version" => 1,
      "group_id" => group_id,
      "request_identity" => request_identity,
      "request_fingerprint" => fingerprint,
      "conversation_id" => Ids.new_conversation_id(),
      "created_at" => now()
    }

    candidate =
      if attrs["automatic_task_place"] == true,
        do: Map.put(candidate, "task_placement", Map.take(attrs, ~w(runs_on session_model))),
        else: candidate

    with {:ok, _group} <- SalixIM.GroupDirectory.get_group(group_id),
         :ok <- require_nonblank(request_identity, "client_request_id") do
      ConversationCreateRequests.reserve(candidate)
    end
  end

  defp create_request_fingerprint(attrs) do
    attrs =
      if attrs["automatic_task_place"] == true, do: Map.delete(attrs, "runs_on"), else: attrs

    attrs
    |> Map.drop(["conversation_id", "created_at", "updated_at"])
    |> :erlang.term_to_binary([:deterministic])
    |> Crypto.hex()
  end

  defp ensure_conversation_id_available(group_id, conversation_id) do
    case SalixIM.ConversationPGStore.read_creation(
           SalixIM.ConversationPGStore.new(group_id, conversation_id)
         ) do
      {:ok, _conversation, _revision} -> {:error, :exists}
      {:error, :not_found} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp now, do: SystemsClock.system_time(:millisecond)

  defp require_nonblank(value, field) do
    if trim(value) == "", do: {:error, {:bad_request, field <> " is required"}}, else: :ok
  end

  defp require_group_id(value), do: require_id(value, "group_id", &Ids.valid_group_id?/1)

  defp require_conversation_id(value),
    do: require_id(value, "conversation_id", &Ids.valid_conversation_id?/1)

  defp require_participant_id(value),
    do: require_id(value, "participant_id", &Ids.valid_participant_id?/1)

  defp require_id(value, field, valid?) do
    value = trim(value)

    cond do
      value == "" -> {:error, {:bad_request, field <> " is required"}}
      valid?.(value) -> {:ok, value}
      true -> {:error, {:bad_request, "invalid " <> field}}
    end
  end

  defp reject_caller_identity(attrs, field) do
    if trim(attrs[field] || attrs[:conversation_id]) == "",
      do: :ok,
      else: {:error, {:bad_request, field <> " is assigned by the conversation owner"}}
  end

  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()
end
