defmodule SalixVerifiedKernel do
  @moduledoc """
  Pure-Elixir verified kernel entry points. The versioned API dispatches
  Session, AgentLoop, and codec operations directly in Elixir terms; Session
  states cross the boundary inside opaque 4-tuple handles.
  """

  # Kernel operations may emit these atoms without receiving them in the input envelope.
  @protocol_atoms [
    :accepted_input,
    # The agent loop (`loop_step`): effects, notices, facts and outcomes.
    :notify,
    :commit,
    :stop,
    :continue,
    :hwm,
    :build_record,
    :run_tools,
    :store_results,
    :commit_planned_results,
    :meter,
    :steered,
    :draft,
    :cancel,
    :cancel_unless_source_send,
    :report,
    :activity,
    :idle,
    :idle_unscoped,
    :llm_failed,
    :tool_calls_started,
    :telemetry,
    :finalize,
    :response_commit,
    :tool_commit,
    :boundary,
    :guard_parked,
    :llm_parked,
    :timers,
    :observations,
    :effect,
    :other,
    :error,
    :guard_failure_parked,
    :guard_failure_foreign_running_work,
    :context_overflow,
    :round_boundary,
    :async_tools_started,
    :committed,
    :ignored,
    :fact,
    :canonical_router,
    :delegates_busy,
    :write,
    :materialize,
    :until_wake,
    :expire,
    :run,
    :set_timer,
    :cancel_timer,
    :wait_for,
    :retry,
    :wait_extended,
    :id,
    :name,
    :args,
    :content,
    :runtime_failure_reply,
    :invalid_tool_side_effect_event,
    :not_a_list,
    :not_a_map,
    :nothing_to_archive,
    :advance,
    :read_segment,
    :create_segment,
    :segment_encode_failed,
    :segment_read_failed,
    :segment_write_failed,
    :deterministic_etf,
    :segment_divergence,
    :archive_ahead,
    :request_batch,
    :request_image,
    :request_result,
    :user_attachment,
    :provider_attachment,
    :image_read,
    :native_content_trusted,
    :protocol,
    :model,
    :api_key,
    :auth_token,
    :base_url,
    :max_tokens,
    :prompt_caching,
    :store,
    :include,
    :context_management,
    :reasoning,
    :thinking,
    :response_format,
    :prompt_cache_key,
    :prompt_cache_ttl,
    :default_headers,
    :first_event,
    :streaming,
    :transient,
    :opened,
    :text,
    :tool,
    :private_reasoning,
    :public_summary,
    :index,
    :fragment,
    :session_active,
    :no_new_live_messages,
    :visible_reply_repair_required,
    :staged_async_result_read_failed,
    :llm_activation_retry_base_ms,
    :check_progress,
    :onboarding?,
    :provider_reply_obligation_rejection,
    :not_scheduled_task_failure,
    :keep,
    :final,
    :assistant,
    :replace_calls,
    :wait,
    :time,
    :resume,
    :salix_agent,
    :valid_response_identity?,
    :valid_terminal_scope?,
    :repair_budget,
    :target_tool,
    :label_results,
    :stamp_result_origin,
    :inherit_result_origin,
    :pending_origin_patch,
    :visible_reply_origin,
    :sanitize_activity_calls,
    :role,
    :report,
    :llm_failed,
    :outcome,
    :effects,
    :activation_scope_missing,
    :activation_scope_mismatch,
    :activation_required,
    :session_busy,
    :session_waiting,
    :session_has_background_tool_work,
    :visible_reply_repair_exhausted,
    :activate,
    :append,
    :authorization,
    :check_router,
    :committed,
    :expire,
    :fallback,
    false,
    :hwm,
    :interrupted,
    :invalid_response_identity,
    :label_result,
    :log,
    :materialize,
    :model_only_result?,
    :no_tool_transition,
    :private_result?,
    :recover,
    :repair_origin?,
    :repair_required?,
    :resume_stable_input,
    :round_pre_llm,
    :run,
    :runtime,
    :sanitize_context,
    :transition,
    :transition_events,
    true,
    :unrepaired_active_round,
    :user,
    :user_reportable_result?,
    :visible_reply_scope,
    :yield,
    :return,
    :perform,
    :write,
    :on_conflict,
    :invalid_session_log_role,
    :checkpoint,
    :action,
    :stage,
    :settled,
    :visible_reply_append_retry,
    :completion_readback,
    :llm_handoff,
    :settlement,
    :workspace,
    :notify,
    :draft_clear,
    :random,
    :authorize,
    :visible_reply_authorization_retry,
    :visible_reply_pre_llm_error,
    :round_status_activation,
    :accept,
    :duplicate,
    :saturated,
    :replaced_scope,
    :retired_scope,
    :visible_reply_scope_changed,
    :window_seq_gap,
    :stale_compaction_snapshot,
    :stale_compaction_view,
    :expected_storage_format,
    :actual_storage_format,
    :expected_summary_sequence,
    :actual_summary_sequence,
    :expected_compacted_through,
    :actual_compacted_through,
    :agent_loop,
    :ready,
    :await_intent,
    :await_tools,
    :await_results,
    :settled,
    :commit_intent,
    :execute_tools,
    :commit_results,
    :continue,
    :stop,
    :ignore,
    :park,
    :terminal_reply,
    :contained_failure,
    :repair_exhausted,
    :async_pause,
    :round_boundary,
    :pause,
    :process,
    :running,
    :retained,
    :retired,
    :accept_result,
    :accept_timeout,
    :accept_down,
    :initial,
    :retry,
    :exhausted,
    :"Elixir.MapSet",
    :__struct__,
    :activation,
    :agent,
    :api_key,
    :command,
    :context,
    :data,
    :detail,
    :effect,
    :error,
    :external,
    :facts,
    false,
    :internal,
    :items,
    :map,
    :none,
    :ok,
    :provider_user,
    :scope,
    :system,
    true,
    :unknown,
    :"Elixir.SalixAgent.InternalSession.State",
    :opened,
    # State envelope fields minted by `new` and `fork`.
    :activity_revision,
    :agent_id,
    :archive_chunks,
    :archived_through,
    :async_result_refs,
    :async_results,
    :async_tool_calls,
    :billing_context,
    :clear_floor,
    :clear_seq,
    :compact_results,
    :compacted_provider_states,
    :compacted_seq,
    :compacted_through,
    :compaction_failure,
    :context_provider_states,
    :conversation_source,
    :conversation_sources,
    :conversation_source_gap,
    :events,
    :flush_id,
    :fork_request_id,
    :handover,
    :handover_cold_cache,
    :hidden,
    :input_dedupe,
    :input_queue,
    :input_round_streak,
    :last_ack_message_id,
    :last_activity_at,
    :last_compaction_recovery,
    :last_seq,
    :live_context_bytes,
    :context_overflow_recovery,
    :messages,
    :name,
    :next_message_id,
    :next_queue_id,
    :platform,
    :provider_compaction,
    :activation_sources,
    :queue_ack_id,
    :redactions,
    :repeated_tool_result_streak,
    :runaway_unsettled_streak,
    :runtime_epoch,
    :runtime_node,
    :segment_catalog,
    :source_agent_id,
    :source_schedule_id,
    :source_session_id,
    :storage_revision,
    :summary_sequence,
    :system_part,
    :system_prompt,
    :task_origin,
    :terminal_reply_ack_hwm,
    :runtime_failure_reply,
    :visible_reply_activation_scope,
    :visible_reply_egress_facts,
    :visible_reply_intent,
    :work_index_reasons,
    :work_index_token,
    :value,
    :failed,
    :lifecycle,
    :query,
    :op,
    :comma_internal_session,
    :invalid_snapshot,
    :unsupported_storage_format,
    :fork_cutoff_below_compaction,
    :legacy_normalization_failed,
    :duplicate_legacy_seq,
    :missing_legacy_reference,
    :queued,
    :stopped,
    :clean,
    :repair_required,
    :repair_exhausted,
    :required,
    :completed,
    :archived,
    :invalid_wait,
    :compaction_threshold,
    :session_input_queue_limit,
    :visible_reply_repair_budget,
    :external_callback_tool_call,
    :process_local_background_tool_run,
    :active,
    :active_source_message_ids,
    :activity,
    :activity_status,
    :activity_status_updated_at,
    :already_resolved,
    :archived,
    :args,
    :argument,
    :badarg,
    :badarith,
    :badkey,
    :badmap,
    :cache_read_input_tokens,
    :cache_write_input_tokens,
    :cas,
    :case_clause,
    :codec,
    :commit_indeterminate,
    :completed_at,
    :config,
    :content,
    :content_kind,
    :created_at,
    :deadline_ms,
    :dedupe_key,
    :delivered_at_ms,
    :diagnostic_visibility,
    :do_not_send_to_llm,
    :done,
    :duration_ms,
    :elapsed_ms,
    :enum_filter_tail,
    :enum_map_tail,
    :enum_reduce_tail,
    :error_class,
    :error_message,
    :execution,
    :execution_timing,
    :failed,
    :failed_llm_call,
    :failed_tool_calls,
    :function_clause,
    :guidance_reason,
    :id,
    :idempotency_key,
    :idle,
    :input,
    :input_time,
    :input_tokens,
    :invalid_observation,
    :invalid_host_event,
    :loop_order,
    :round_order,
    :invalid_session_id,
    :invalid_session_snapshot,
    :session_agent_id_mismatch,
    :session_id_mismatch,
    :session_key_mismatch,
    :invalid_term,
    :invalid_term_depth,
    :kind,
    :llm_failure_activation_cap,
    :llm_failure_streak,
    :message_id,
    :messaging,
    :model,
    nil,
    :no_wake,
    :not_found,
    :not_scheduled,
    :observe,
    :observe_time,
    :output,
    :output_tokens,
    :overdue_ms,
    :paused,
    :pending,
    :pending_external_callback_tool_calls,
    :provider_meta,
    :public_summary,
    :queue_id,
    :raised,
    :reason,
    :record_input_through,
    :reduce,
    :repair_outcome,
    :repeated_tool_result_cap,
    :request_compacted_through,
    :request_id,
    :request_input_through,
    :request_summary_sequence,
    :response_identity,
    :result_ref,
    :result_seq,
    :resume,
    :retryable,
    :role,
    :round_id,
    :roundtrip,
    :runaway_unsettled_round_cap,
    :runtime_message_id,
    :salix_agent,
    :schema,
    :scheduled,
    :seq,
    :session,
    :session_id,
    :source,
    :source_call,
    :source_message_id,
    :source_message_ids,
    :source_refs,
    :source_tool_call_id,
    :started_at,
    :status,
    :step,
    :storage_format,
    :summary,
    :thinking,
    :time,
    :timeout_seconds,
    :tool_call_id,
    :tool_call_ids,
    :tool_calls,
    :tool_name,
    :trace_id,
    :transcript_hwm,
    :trusted_attachment_refs,
    :trusted_origin,
    :trusted_origin_source_message_ids,
    :trusted_origins,
    :turn_id,
    :type,
    :visible_reply_origin,
    :visible_reply_phase,
    :visible_reply_repair,
    :wait,
    :wait_id,
    :waiting,
    :wire,
    # Historical Session ETF snapshots retain this atom, without an execution path.
    :workflow_context
  ]

  # Additional atoms referenced by Session reducers, storage deltas, and
  # historical Lean snapshots. Keeping them in this facade guarantees `:safe`
  # ETF decoding succeeds even in interactive code-loading VMs before any
  # `SalixVerifiedKernel.Session.*` module has been loaded.
  @session_atoms [
    :__absent__,
    :__exception__,
    :_guidance_error,
    :acc,
    :acknowledged,
    :acting_source_message_id,
    :activate_fast,
    :activation_error,
    :activation_facts,
    :activation_materialization,
    :activation_next,
    :activation_plan,
    :activation_read,
    :admit,
    :afresh,
    :after_compaction,
    :agent_group_id,
    :annotate_message,
    :annotate_messages,
    :apply_recovery,
    :archive_refs,
    :archived_record,
    :as,
    :async_result,
    :at_ms,
    :attachment_source,
    :await,
    :await_fence,
    :back,
    :baseline,
    :below_threshold,
    :binary,
    :blocked,
    :call,
    :call_envelope,
    :call_failed,
    :call_id?,
    :call_model,
    :candidate,
    :cap,
    :capability_deadline_ms,
    :capability_error_since_ms,
    :capability_observation,
    :capability_request_id,
    :capability_retry_at_ms,
    :capability_sync_failed,
    :capability_unknown,
    :cas_result,
    :cas_revision,
    :case,
    :catalog,
    :ceiling,
    :clear,
    :clock,
    :cold_cache,
    :commit_delta,
    :compact,
    :compact_round,
    :compacted,
    :compaction,
    :compaction_facts,
    :compaction_prepare,
    :compare,
    :completion_mode,
    :completion_tokens,
    :configured,
    :consecutive_llm_failures,
    :consecutive_repeated_tool_results,
    :consecutive_unsettled_rounds,
    :cont,
    :context_cap,
    :context_key,
    :context_overflow_failure,
    :context_overflow_pending?,
    :context_provider_runtime_message_must_be_no_wake,
    :context_provider_state_event_removed,
    :control,
    :conversation_id,
    :conversation_input,
    :cost,
    :create,
    :created,
    :crypto,
    :current,
    :declined,
    :dedupe_added,
    :delivery_must_come_from_queue,
    :delta,
    :deterministic,
    :direct_poll,
    :dispose,
    :disposition,
    :drain,
    :durable_fence,
    :effect_result,
    :emit,
    :enabled,
    :encode,
    :entries,
    :environment_id,
    :erlang,
    :event_phase,
    :evictable_tokens,
    :exclude_onboarding,
    :executed,
    :exists,
    :export,
    :extend,
    :external_callback,
    :failure,
    :fallback_activate,
    :fallback_key,
    :fast,
    :fast_activation,
    :fast_end,
    :fast_fallback,
    :fence,
    :fence_clean,
    :fence_reject,
    :fence_start,
    :fence_view,
    :file_ref,
    :finish_output,
    :fresh,
    :generation,
    :get,
    :guard,
    :guard_disposition_pending,
    :guard_disposition_pending?,
    :guard_failure_cleanup_events,
    :guard_failure_local_settlement,
    :guard_failure_prepare,
    :guard_notice,
    :guard_recovery,
    :guidance_error,
    :guidance_tool,
    :halt,
    :handoff,
    :handover_cost_micros,
    :held,
    :hit,
    :identity_result,
    :improper,
    :init,
    :inline_attachments,
    :inline_results,
    :input_hits,
    :input_round_budget_exhausted?,
    :input_round_cap,
    :invalid_capability_request_sync,
    :invalid_compaction_prepare,
    :invalid_delivery_events,
    :invalid_event,
    :invalid_events,
    :invalid_held,
    :invalid_instruction,
    :invalid_internal_session_activity_status,
    :invalid_internal_session_status,
    :invalid_loop_outcome,
    :invalid_loop_step,
    :invalid_plan_outcome,
    :invalid_provider_card_obligation,
    :invalid_provider_reply_obligation_resolution,
    :invalid_queue_consume,
    :invalid_queue_kind,
    :invalid_repair,
    :invalid_restart_plan,
    :invalid_restart_request,
    :invalid_round_request,
    :invalid_runtime_failure_reply,
    :invalid_segment,
    :invalid_tool_result_bytes,
    :invalid_tool_result_chars,
    :invalid_tool_result_error_flag,
    :invalid_tool_result_json,
    :invalid_tool_result_ref,
    :invalid_tool_result_sha256,
    :invalid_tool_result_status,
    :invalid_tool_result_timestamp,
    :invalid_tool_result_tool_call_id,
    :invalid_tool_result_tool_name,
    :invalid_transcript_seed_entry,
    :invalid_transcript_seed_role,
    :invalid_visible_reply_activation_event,
    :invalid_visible_reply_activation_identity,
    :invalid_visible_reply_activation_scope,
    :invalid_visible_reply_lifecycle_event,
    :invalid_visible_reply_repair_status,
    :is_pending,
    :keep_cost_micros,
    :landed,
    :last,
    :line,
    :llm_failure_ack?,
    :llm_failures_exhausted?,
    :llm_retry_metadata,
    :load,
    :loaded,
    :loop,
    :loop_end,
    :loop_ended_without_outcome,
    :lost,
    :lower,
    :manual,
    :maps,
    :marginal_min_tokens,
    :mark_result,
    :materialize_pending_input_events,
    :maybe_compact,
    :message,
    :metadata,
    :miniskills,
    :minor_version,
    :miss,
    :missing,
    :mode,
    :model_failure,
    :model_lost,
    :model_messages,
    :model_response,
    :neutral,
    :neutral_provider_request,
    :new,
    :next,
    :no_reply,
    :no_tool_closed_boundary,
    :nomatch,
    :nonce,
    :normal,
    :normalize,
    :not_rebuildable,
    :not_recoverable,
    :now_ms,
    :ok_for,
    :onboarding_authority_required?,
    :onboarding_settlement,
    :open,
    :operations,
    :optional_on_send,
    :output_committed,
    :output_preparation,
    :overflow,
    :override,
    :padding,
    :params,
    :participant_id,
    :path,
    :payload,
    :permanent,
    :persist,
    :pg_committed,
    :pg_input,
    :pg_prepare,
    :phase,
    :plan,
    :planned,
    :platform_reminder,
    :pre_deliveries,
    :prepare_activation,
    :prepare_response,
    :prepared,
    :prepared_round,
    :prepend,
    :process_fast,
    :profile,
    :profile_id,
    :prompt_tokens,
    :proper,
    :provider,
    :provider_reply_obligations,
    :read,
    :read_result,
    :rebase_archive_commit,
    :rebuild,
    :reconcile,
    :reconcile_capability,
    :record,
    :recover_overflow,
    :recovery_failure,
    :recovery_policy,
    :redact_session_event_removed,
    :refresh,
    :rejected,
    :remaining,
    :repair,
    :repair_commit,
    :repair_read,
    :repeated_tool_result_tool,
    :repeated_tool_results_exhausted?,
    :reply,
    :reply_intent,
    :reprocess,
    :reset,
    :resource_bound,
    :response_stale?,
    :responses_items,
    :restart,
    :restart_encode,
    :restart_plan,
    :restart_plan_fuel,
    :result,
    :results_stored,
    :resume_restart,
    :revision,
    :round,
    :round_abandon,
    :round_config,
    :round_facts,
    :round_failed,
    :round_failure,
    :round_outcome,
    :round_prepare,
    :round_request,
    :round_run,
    :rounds_since_fresh_input,
    :run_round,
    :runaway_unsettled_rounds_exhausted?,
    :runtime_message_identity_required,
    :runtime_message_must_come_from_queue,
    :runtime_message_type,
    :safe,
    :sanitize,
    :sanitize_calls,
    :schema_error,
    :seen,
    :sequential,
    :session_archive,
    :session_archive_cursor,
    :session_batch,
    :session_batch_next,
    :session_batch_observe,
    :session_command_driver,
    :session_command_driver_batch,
    :session_command_driver_confirmed,
    :session_command_driver_effect,
    :session_command_driver_fence,
    :session_command_driver_fencing,
    :session_command_driver_pg,
    :session_command_driver_pg_batch,
    :session_command_driver_query,
    :session_command_driver_rejected,
    :session_command_driver_write,
    :session_command_driver_write_time,
    :session_commit,
    :session_committed_revision,
    :session_delta_batch,
    :session_delta_observe,
    :session_fence,
    :session_fence_batch,
    :session_fence_cas,
    :session_fence_prepared,
    :session_fence_preparing,
    :session_fence_stamped,
    :session_fresh_revision,
    :session_pending,
    :session_pending_revision,
    :session_read,
    :session_read_loading,
    :session_read_pending,
    :session_revision,
    :session_revision_plan,
    :session_revision_plan_batch,
    :session_step_fuel,
    :settle,
    :settle_tool_batch,
    :settlement_indeterminate,
    :sha256,
    :silent,
    :speculate,
    :speculative,
    :stage_conversation,
    :staged,
    :staged_result,
    :stamp,
    :stamped,
    :standalone_context_provider_event_removed,
    :start,
    :started,
    :storage_commit_pending,
    :summary_message_must_be_no_wake,
    :switch,
    :syntax,
    :tag,
    :terminal_guidance,
    :threshold,
    :to,
    :tokens,
    :tool_batch_checkpoint,
    :tool_continuation,
    :tool_ids,
    :tool_result_ref_conflict,
    :tool_result_stored,
    :tool_use_id,
    :tools_done,
    :touch_ms,
    :transcript_seed_content_required,
    :transcript_seed_entries_required,
    :transcript_seed_invalid_tool_calls,
    :transcript_seed_stable_identity_required,
    :transcript_seed_tool_call_id_required,
    :transcript_seed_tool_calls_only_supported_on_assistant,
    :ttl_ms,
    :unexpected_event,
    :unstarted,
    :unsupported_loop_effect,
    :used,
    :user_message_identity_required,
    :user_message_role_invalid,
    :user_reportable,
    :validate_write,
    :view,
    :wait_for_extension_ceiling_seconds,
    :wait_timeout,
    :wait_timeout_event,
    :wake,
    :window,
    :working,
    :write_hits,
    :write_result
  ]

  # An exported literal keeps these atoms in the loaded BEAM module even when
  # compiler optimization removes unused expressions.
  @doc false
  def protocol_atoms, do: @protocol_atoms ++ @session_atoms

  @doc false
  def ensure_atoms_loaded do
    unless :persistent_term.get({__MODULE__, :atoms_loaded}, false) do
      _ = Application.load(:salix_verified_kernel)

      case Application.spec(:salix_verified_kernel, :modules) do
        modules when is_list(modules) and modules != [] ->
          :code.ensure_modules_loaded(modules)
          :persistent_term.put({__MODULE__, :atoms_loaded}, true)

        _ ->
          :ok
      end
    end

    :ok
  end

  def invoke(:agent_loop, operation, payload) when is_atom(operation),
    do: SalixVerifiedKernel.AgentLoop.invoke(operation, payload)

  def invoke(:codec, :roundtrip, payload), do: {:ok, payload}

  def invoke(domain, operation, _payload) when is_atom(domain) and is_atom(operation),
    do: {:error, :wire, "unsupported_request"}

  @doc false
  def invoke_session(resident, operation, payload) when is_atom(operation),
    do: call_session(resident, :session, operation, payload)

  @doc false
  def invoke_session_archive(resident, operation, payload),
    do: call_session(resident, :session_archive, operation, payload)

  @doc false
  def invoke_session_commit(resident, operation, payload),
    do: call_session(resident, :session_commit, operation, payload)

  @doc false
  def invoke_session_batch(resident, operation, payload),
    do: call_session(resident, :session_batch, operation, payload)

  @doc false
  def invoke_session_pending(resident, operation, payload),
    do: call_session(resident, :session_pending, operation, payload)

  @doc false
  def invoke_session_fence(resident, operation, payload),
    do: call_session(resident, :session_fence, operation, payload)

  @doc false
  def invoke_session_revision(resident, operation, payload),
    do: call_session(resident, :session_revision, operation, payload)

  @doc false
  def invoke_session_read(resident, operation, payload),
    do: call_session(resident, :session_read, operation, payload)

  @doc false
  def invoke_session_command_driver(resident, operation, payload),
    do: call_session(resident, :session_command_driver, operation, payload)

  defp call_session(resident, domain, operation, payload) do
    case SalixVerifiedKernel.Session.Dispatch.call(resident, domain, operation, payload) do
      {next, {:ok, result}} -> {:ok, next, result}
      {_next, {:error, owner, code}} -> {:error, owner, code}
    end
  end
end

defmodule SalixVerifiedKernel.Session do
  @moduledoc """
  Session operations over the explicit pure-data schema. The caller supplies
  clock and configuration observations. Custom Elixir protocols are not called.

  The Session state is resident in the kernel. `open/1`, `new/3`, and `load/1`
  admit a state once; `step/2`, `resume/2`, `lifecycle/3`, and `query/3` work
  by reference; `persist/1` and `export/1` return data. A continuation token
  holds a reference to the resident state and only data otherwise, so
  observations never copy the state.

  `step/2` also accepts a state map for one transition and returns the next
  state as data; that form opens and exports around a single transition.
  """

  @typedoc "A handle wrapping an immutable pure-Elixir Session state."
  @type handle :: {:verified_kernel, 1, :session_state, term()}

  @typedoc "A handle wrapping an immutable pure-Elixir revision cursor."
  @type revision :: {:verified_kernel, 1, :session_revision, term()}

  @typedoc "A pending observation over a Session state."
  @type token :: {:verified_kernel, 1, :session, term(), term(), :resident | :state}

  @type outcome(next) ::
          {:done, next}
          | {:observe_time, token()}
          | {:observe_config, atom(), atom(), term(), token()}

  defguard is_handle(value)
           when is_tuple(value) and tuple_size(value) == 4 and elem(value, 0) == :verified_kernel and
                  elem(value, 2) == :session_state

  @doc "Admits a Session state into the kernel, as given, and returns its handle."
  @spec open(map()) :: handle()
  def open(state) when is_map(state) do
    {:ok, resident, :opened} = drive(nil, :open, state)
    handle(resident)
  end

  @doc """
  No-op kept for handle lifecycle compatibility now that Session states are
  immutable Erlang terms managed directly by BEAM GC.
  """
  @spec release(handle() | revision()) :: :ok
  def release({:verified_kernel, 1, kind, _resident})
      when kind in [:session_state, :session_revision],
      do: :ok

  @doc "Returns the resident Session state as data. For tests and one-off tools."
  @spec export(handle()) :: map()
  def export({:verified_kernel, 1, :session_state, resident}) do
    {:ok, _resident, state} = drive(resident, :export, nil)
    state
  end

  @doc "`State.new/3`: a normalized fresh session."
  @spec new(String.t(), String.t(), map()) :: handle()
  def new(agent_id, session_id, attrs \\ %{}) when is_map(attrs) do
    {:done, handle} =
      settle(nil |> drive(:new, {{agent_id, session_id, attrs}, prelude()}) |> outcome(:resident))

    handle
  end

  @doc "Admits stored snapshot bytes exactly as written, without normalization."
  @spec admit(binary()) :: {:ok, handle()} | {:error, :invalid_snapshot}
  def admit(bytes) when is_binary(bytes) do
    case settle(nil |> drive(:admit, bytes) |> outcome(:resident)) do
      {:done, handle} -> {:ok, handle}
      {:failed, reason} -> {:error, reason}
    end
  end

  @doc "Admits a stored snapshot (ETF bytes, already decompressed) and normalizes it."
  @spec load(binary()) :: {:ok, handle()} | {:error, :invalid_snapshot}
  def load(bytes) when is_binary(bytes) do
    case settle(nil |> drive(:load, {bytes, prelude()}) |> outcome(:resident)) do
      {:done, handle} -> {:ok, handle}
      {:failed, reason} -> {:error, reason}
    end
  end

  @doc "The snapshot ETF bytes of the persistable state, `{:comma_internal_session, 3, state}`."
  @spec persist(handle()) :: binary()
  def persist({:verified_kernel, 1, :session_state, resident}) do
    {:ok, _resident, bytes} = drive(resident, :persist, nil)
    bytes
  end

  @doc """
  Runs a lifecycle operation (`:normalize`, `:prepare_write`, `:fork`) over the
  resident state. `{:ok, handle}` on success, `{:error, reason}` when the
  operation reports a failure.
  """
  @spec lifecycle(handle(), atom(), term()) :: {:ok, handle()} | {:error, term()}
  def lifecycle({:verified_kernel, 1, :session_state, resident}, name, args \\ nil)
      when is_atom(name) do
    case settle(resident |> drive(:lifecycle, {name, args, prelude()}) |> outcome(:resident)) do
      {:done, handle} -> {:ok, handle}
      {:failed, reason} -> {:error, reason}
    end
  end

  @doc "Runs a query over the resident state and returns its value."
  @spec query(handle(), atom(), term()) :: term()
  def query(handle, name, args \\ nil)

  def query({:verified_kernel, 1, :session_state, _resident} = handle, :loop_step, args),
    do: SalixVerifiedKernel.Session.Loop.step(handle, args)

  def query({:verified_kernel, 1, :session_state, _resident} = handle, :session_step, args),
    do: SalixVerifiedKernel.Session.Drive.step(handle, args, nil)

  def query({:verified_kernel, 1, :session_state, _resident} = handle, :session_repair, args),
    do: SalixVerifiedKernel.Session.Drive.repair(handle, args, nil)

  def query({:verified_kernel, 1, :session_state, resident}, name, args)
      when is_atom(name) do
    {:value, value} =
      settle(resident |> drive(:query, {name, args, prelude()}) |> outcome(:resident))

    finish_provider_request(name, value)
  end

  @doc "Runs a resident query with a request-local external data reader."
  def query({:verified_kernel, 1, :session_state, _resident} = handle, :loop_step, args, read)
      when is_function(read, 1),
      do: SalixVerifiedKernel.Session.Loop.step(handle, args, read)

  def query({:verified_kernel, 1, :session_state, _resident} = handle, :session_step, args, read)
      when is_function(read, 1),
      do: SalixVerifiedKernel.Session.Drive.step(handle, args, read)

  def query(
        {:verified_kernel, 1, :session_state, _resident} = handle,
        :session_repair,
        args,
        read
      )
      when is_function(read, 1),
      do: SalixVerifiedKernel.Session.Drive.repair(handle, args, read)

  def query({:verified_kernel, 1, :session_state, resident}, name, args, read)
      when is_atom(name) and is_function(read, 1) do
    finish_provider_request(
      name,
      query_result(drive(resident, :query, {name, args, prelude()}), read)
    )
  end

  defp finish_provider_request(
         :provider_dispatch,
         {:neutral_provider_request, protocol, cfg, messages, tools, mode}
       ),
       do: encode_provider_request(protocol, cfg, messages, tools, mode)

  defp finish_provider_request(
         :round_request,
         {:ok, {:neutral_provider_request, protocol, cfg, messages, tools, mode}, facts}
       ),
       do: {:ok, encode_provider_request(protocol, cfg, messages, tools, mode), facts}

  defp finish_provider_request(_name, value), do: value

  defp encode_provider_request(protocol, cfg, messages, tools, mode) do
    mode = if is_binary(mode), do: mode, else: ""
    SalixVerifiedKernel.Provider.call(:encoded_body, {protocol, cfg, messages, tools, mode})
  end

  @doc false
  def archive_publication({:verified_kernel, 1, :session_state, resident}, line, io) do
    archive_result(SalixVerifiedKernel.invoke_session_archive(resident, :start, line), io)
  end

  @doc false
  def archive_cut({:verified_kernel, 1, :session_state, resident}, line, bytes) do
    {:ok, _resident, result} =
      SalixVerifiedKernel.invoke_session_archive(resident, :plan, {line, bytes})

    result
  end

  @doc false
  def start_storage_commit({:verified_kernel, 1, :session_state, resident}, key, base) do
    case SalixVerifiedKernel.invoke_session_commit(resident, :start, {key, base}) do
      {:ok, cursor, {:cas, _, _, _} = request} ->
        {{:verified_kernel, 1, :storage_commit, cursor}, request}

      {:ok, _cursor, {:error, reason}} ->
        raise_kernel(reason)
    end
  end

  @doc false
  def resume_storage_commit({:verified_kernel, 1, :storage_commit, cursor}, result) do
    {:ok, _state, response} = SalixVerifiedKernel.invoke_session_commit(cursor, :resume, result)
    response
  end

  @doc false
  def apply_batch(session, events, report \\ fn _, _ -> :ok end)
  def apply_batch(session, [], _report), do: session

  def apply_batch({:verified_kernel, 1, :session_state, resident}, events, report)
      when is_list(events) and is_function(report, 2) do
    invoke = &SalixVerifiedKernel.invoke_session_batch/3
    invoke.(resident, :start, events) |> batch_next(report, invoke) |> handle()
  end

  @doc false
  def start_pending_revision({:verified_kernel, 1, :session_state, resident}, revision) do
    {:ok, pending, {:done}} =
      SalixVerifiedKernel.invoke_session_pending(resident, :init, revision)

    {:verified_kernel, 1, :pending_revision, pending}
  end

  @doc false
  def start_revision({:verified_kernel, 1, :session_state, resident}, revision) do
    operation = if is_nil(revision), do: :fresh, else: :init

    {:ok, cursor, {:done}} =
      SalixVerifiedKernel.invoke_session_revision(resident, operation, revision)

    {:verified_kernel, 1, :session_revision, cursor}
  end

  @doc false
  def read_revision(agent_id, session_id, read) when is_function(read, 2) do
    SalixVerifiedKernel.invoke_session_read(nil, :start, {agent_id, session_id})
    |> read_revision_result(read)
  end

  defp read_revision_result({:ok, cursor, {:read, key}}, read) do
    read.(key, fn result ->
      SalixVerifiedKernel.invoke_session_read(cursor, :read_result, {result, prelude()})
      |> read_revision_result(read)
    end)
  end

  defp read_revision_result({:ok, cursor, {:observe, :time}}, read) do
    SalixVerifiedKernel.invoke_session_read(
      cursor,
      :resume,
      {:observed_time, now()}
    )
    |> read_revision_result(read)
  end

  defp read_revision_result({:ok, cursor, {:observe, {:config, app, key, default}}}, read) do
    SalixVerifiedKernel.invoke_session_read(
      cursor,
      :resume,
      {:observed_config, Application.get_env(app, key, default)}
    )
    |> read_revision_result(read)
  end

  defp read_revision_result({:ok, cursor, {:loaded}}, _read),
    do: {:ok, {:verified_kernel, 1, :session_revision, cursor}}

  defp read_revision_result({:ok, _cursor, {:error, reason}}, _read), do: {:error, reason}

  @doc false
  def revision_view({:verified_kernel, 1, :session_revision, cursor}) do
    {:ok, state, {:revision, etag, pending}} =
      SalixVerifiedKernel.invoke_session_revision(cursor, :working, nil)

    {handle(state), etag, pending}
  end

  @doc false
  def revision_pending?({:verified_kernel, 1, :session_revision, cursor}) do
    {:ok, _cursor, {:pending, pending}} =
      SalixVerifiedKernel.invoke_session_revision(cursor, :is_pending, nil)

    pending
  end

  @doc false
  def revision_baseline({:verified_kernel, 1, :session_revision, cursor}) do
    {:ok, baseline, {:done}} =
      SalixVerifiedKernel.invoke_session_revision(cursor, :baseline, nil)

    {:verified_kernel, 1, :session_revision, baseline}
  end

  @doc false
  def revision_metadata({:verified_kernel, 1, :session_revision, cursor}) do
    {:ok, _cursor, {:metadata, events, hwm}} =
      SalixVerifiedKernel.invoke_session_revision(cursor, :metadata, nil)

    {events, hwm}
  end

  @doc false
  def revision_delta({:verified_kernel, 1, :session_revision, cursor}) do
    case SalixVerifiedKernel.invoke_session_revision(cursor, :delta, nil) do
      {:ok, _cursor, {:value, delta}} -> {:ok, delta}
      {:ok, _cursor, {:raised, reason}} -> raise_kernel(reason)
    end
  end

  @doc false
  def commit_revision_delta({:verified_kernel, 1, :session_revision, cursor}, revision) do
    case SalixVerifiedKernel.invoke_session_revision(cursor, :commit_delta, revision) do
      {:ok, committed, {:done}} -> {:verified_kernel, 1, :session_revision, committed}
      {:ok, _cursor, {:raised, reason}} -> raise_kernel(reason)
    end
  end

  @doc false
  def rebase_archive_commit(
        {:verified_kernel, 1, :session_revision, cursor},
        revision,
        expected_through,
        new_through,
        added_catalog,
        added_refs
      ) do
    args = {revision, expected_through, new_through, added_catalog, added_refs}

    case SalixVerifiedKernel.invoke_session_revision(cursor, :rebase_archive_commit, args) do
      {:ok, committed, {:done}} -> {:ok, {:verified_kernel, 1, :session_revision, committed}}
      {:ok, _cursor, {:fallback}} -> :fallback
      {:ok, _cursor, {:raised, reason}} -> raise_kernel(reason)
    end
  end

  @doc false
  def add_input_hits({:verified_kernel, 1, :session_revision, cursor}, hits) do
    {:ok, next, {:done}} = SalixVerifiedKernel.invoke_session_revision(cursor, :input_hits, hits)
    {:verified_kernel, 1, :session_revision, next}
  end

  @doc false
  def write_revision({:verified_kernel, 1, :session_revision, cursor}, events, hwm, report) do
    invoke = &SalixVerifiedKernel.invoke_session_revision/3
    result = invoke.(cursor, :write, {events, hwm})
    {:verified_kernel, 1, :session_revision, batch_next(result, report, invoke)}
  end

  @doc false
  def plan_revision({:verified_kernel, 1, :session_revision, cursor}, mode, report) do
    SalixVerifiedKernel.invoke_session_revision(cursor, :plan, {mode, prelude()})
    |> plan_next(report)
  end

  defp plan_next({:ok, cursor, {:planned, {outcome, changed}}}, _report),
    do: {{:verified_kernel, 1, :session_revision, cursor}, outcome, changed}

  defp plan_next({:ok, _cursor, {:error, reason}}, _report), do: raise_kernel(reason)

  defp plan_next({:ok, cursor, {:next}}, report) do
    cursor
    |> batch_event(report, &SalixVerifiedKernel.invoke_session_revision/3)
    |> plan_next(report)
  end

  defp plan_next(result, report) do
    result
    |> batch_observe(&SalixVerifiedKernel.invoke_session_revision/3)
    |> plan_next(report)
  end

  @doc false
  def start_command(
        {:verified_kernel, 1, :session_revision, cursor},
        command,
        args,
        checkpoint,
        report
      ) do
    SalixVerifiedKernel.invoke_session_command_driver(
      cursor,
      :start,
      {{command, args, checkpoint}, prelude()}
    )
    |> command_next(report)
  end

  @doc false
  def command_step({:verified_kernel, 1, :command_driver, cursor}, operation, result, report) do
    SalixVerifiedKernel.invoke_session_command_driver(cursor, operation, result)
    |> command_next(report)
  end

  @doc false
  def command_revision({:verified_kernel, 1, :command_driver, cursor}) do
    {:ok, revision, {:done}} =
      SalixVerifiedKernel.invoke_session_command_driver(cursor, :revision, nil)

    {:verified_kernel, 1, :session_revision, revision}
  end

  defp command_next({:ok, cursor, {:next}}, report) do
    cursor
    |> batch_event(report, &SalixVerifiedKernel.invoke_session_command_driver/3)
    |> command_next(report)
  end

  defp command_next(result, report) do
    case batch_observe(result, &SalixVerifiedKernel.invoke_session_command_driver/3) do
      {:ok, _cursor, {:next}} = next -> command_next(next, report)
      {:ok, _cursor, {:raised, reason}} -> raise_kernel(reason)
      {:ok, cursor, response} -> {{:verified_kernel, 1, :command_driver, cursor}, response}
    end
  end

  @doc false
  def write_pending_revision(
        {:verified_kernel, 1, :pending_revision, pending},
        events,
        hwm,
        report
      ) do
    invoke = &SalixVerifiedKernel.invoke_session_pending/3
    result = invoke.(pending, :write, {events, hwm})
    {:verified_kernel, 1, :pending_revision, batch_next(result, report, invoke)}
  end

  @doc false
  def pending_working({:verified_kernel, 1, :pending_revision, pending}) do
    {:ok, working, {:done}} = SalixVerifiedKernel.invoke_session_pending(pending, :working, nil)
    handle(working)
  end

  @doc false
  def pending_baseline({:verified_kernel, 1, :pending_revision, pending}) do
    {:ok, baseline, {:baseline, etag}} =
      SalixVerifiedKernel.invoke_session_pending(pending, :baseline, nil)

    {handle(baseline), etag}
  end

  @doc false
  def pending_metadata({:verified_kernel, 1, :pending_revision, pending}) do
    {:ok, _pending, {:metadata, events, hwm}} =
      SalixVerifiedKernel.invoke_session_pending(pending, :metadata, nil)

    {events, hwm}
  end

  @doc false
  def start_revision_fence({:verified_kernel, 1, :command_driver, input}, key) do
    invoke = &SalixVerifiedKernel.invoke_session_command_driver/3

    case input |> invoke.(:fence_start, {key, prelude()}) |> batch_observe(invoke) do
      {:ok, fence, {:prepared}} -> {:ok, {:verified_kernel, 1, :command_driver, fence}}
      {:ok, _fence, {:rejected, reason}} -> {:error, reason}
    end
  end

  def start_revision_fence({:verified_kernel, 1, kind, pending}, key)
      when kind in [:pending_revision, :session_revision] do
    invoke = &SalixVerifiedKernel.invoke_session_fence/3

    case pending |> invoke.(:start, {key, prelude()}) |> batch_observe(invoke) do
      {:ok, fence, {:prepared}} -> {:ok, {:verified_kernel, 1, :revision_fence, fence}}
      {:ok, _fence, {:error, reason}} -> {:error, reason}
    end
  end

  @doc false
  def fence_prepared_state({:verified_kernel, 1, :command_driver, input}) do
    {:ok, state, {:done}} =
      SalixVerifiedKernel.invoke_session_command_driver(input, :fence_view, nil)

    handle(state)
  end

  def fence_prepared_state({:verified_kernel, 1, :revision_fence, fence}) do
    {:ok, state, {:done}} = SalixVerifiedKernel.invoke_session_fence(fence, :view, nil)
    handle(state)
  end

  @doc false
  def stamp_revision_fence({:verified_kernel, 1, kind, fence}, metadata, report)
      when kind in [:revision_fence, :command_driver] do
    invoke = fence_invoke(kind)
    result = invoke.(fence, :stamp, metadata)
    {:verified_kernel, 1, kind, fence_metadata_next(result, report, invoke)}
  end

  defp fence_invoke(:revision_fence), do: &SalixVerifiedKernel.invoke_session_fence/3
  defp fence_invoke(:command_driver), do: &SalixVerifiedKernel.invoke_session_command_driver/3

  defp fence_metadata_next({:ok, fence, {:stamped}}, _report, _invoke), do: fence

  defp fence_metadata_next({:ok, fence, {:next}}, report, invoke) do
    fence
    |> batch_event(report, invoke)
    |> fence_metadata_next(report, invoke)
  end

  @doc false
  def encode_revision_fence({:verified_kernel, 1, kind, fence})
      when kind in [:revision_fence, :command_driver] do
    case fence_invoke(kind).(fence, :encode, nil) do
      {:ok, committing, {:cas, _, _, _} = request} ->
        {{:verified_kernel, 1, kind, committing}, request}

      {:ok, _fence, {:error, reason}} ->
        raise_kernel(reason)

      {:ok, _fence, {:rejected, reason}} ->
        raise_kernel(reason)
    end
  end

  @doc false
  def resume_revision_fence({:verified_kernel, 1, :revision_fence, fence}, result) do
    case SalixVerifiedKernel.invoke_session_fence(fence, :cas_result, result) do
      {:ok, state, {:ok, etag}} -> {:ok, handle(state), etag}
      {:ok, state, {:error, reason}} -> {:error, if(state, do: handle(state)), reason}
    end
  end

  @doc false
  def resume_revision_fence_cursor({:verified_kernel, 1, :command_driver, input}, result) do
    case SalixVerifiedKernel.invoke_session_command_driver(input, :cas_result, result) do
      {:ok, confirmed, {:committed}} ->
        {:ok, {:verified_kernel, 1, :command_driver, confirmed}}

      {:ok, rejected, {:rejected, reason}} ->
        {:ok, candidate, {:done}} =
          SalixVerifiedKernel.invoke_session_command_driver(rejected, :candidate, nil)

        {:error, handle(candidate), reason}

      {:ok, nil, {:error, reason}} ->
        {:error, nil, reason}
    end
  end

  def resume_revision_fence_cursor({:verified_kernel, 1, :revision_fence, fence}, result) do
    case SalixVerifiedKernel.invoke_session_fence(fence, :cas_revision, result) do
      {:ok, cursor, {:committed}} -> {:ok, {:verified_kernel, 1, :session_revision, cursor}}
      {:ok, state, {:error, reason}} -> {:error, if(state, do: handle(state)), reason}
    end
  end

  defp batch_next({:ok, resident, {:done}}, _report, _invoke), do: resident
  defp batch_next({:ok, _resident, {:raised, reason}}, _report, _invoke), do: raise_kernel(reason)

  defp batch_next({:ok, resident, {:next}}, report, invoke) do
    resident |> batch_event(report, invoke) |> batch_next(report, invoke)
  end

  defp batch_event(resident, report, invoke) do
    started = Application.get_env(:salix_verified_kernel, :clock, System).monotonic_time()

    completed =
      try do
        resident
        |> invoke.(:run, prelude())
        |> batch_observe(invoke)
      catch
        kind, reason ->
          report_batch(report, "error", started)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    report_batch(report, "ok", started)
    completed
  end

  defp batch_observe({:ok, resident, {:observe, :time}}, invoke),
    do:
      resident
      |> invoke.(
        :resume,
        {:ok, now()}
      )
      |> batch_observe(invoke)

  defp batch_observe({:ok, resident, {:observe, {:config, app, key, default}}}, invoke),
    do:
      resident
      |> invoke.(
        :resume,
        {:ok, Application.get_env(app, key, default)}
      )
      |> batch_observe(invoke)

  defp batch_observe({:ok, _resident, {:raised, reason}}, _invoke), do: raise_kernel(reason)
  defp batch_observe({:ok, _resident, {:error, _reason}} = result, _invoke), do: result

  defp batch_observe({:ok, _resident, {phase, _value}} = result, _invoke)
       when phase in [:validate_write, :effect, :rejected, :planned],
       do: result

  defp batch_observe({:ok, _resident, {:return, _result, _checkpoint}} = result, _invoke),
    do: result

  defp batch_observe({:ok, _resident, {phase}} = result, _invoke)
       when phase in [:done, :next, :prepared, :stamped, :fence, :committed],
       do: result

  defp report_batch(report, outcome, started) do
    report.(outcome, started)
  catch
    _, _ -> :ok
  end

  defp archive_result({:ok, _resident, {:advance, event}}, _io), do: {:advance, event}
  defp archive_result({:ok, _resident, {:ok, :nothing_to_archive} = result}, _io), do: result
  defp archive_result({:ok, _resident, {:error, _} = error}, _io), do: error

  defp archive_result({:ok, resident, request}, io) do
    observation =
      case request do
        {:request_batch, requests} -> Enum.map(requests, io)
        request -> io.(request)
      end

    archive_result(SalixVerifiedKernel.invoke_session_archive(resident, :resume, observation), io)
  end

  defp query_result({:ok, _resident, {:value, value}}, _read), do: value

  defp query_result({:ok, resident, {:observe, request, token}}, read) do
    value =
      case request do
        :time -> now()
        {:config, app, key, default} -> Application.get_env(app, key, default)
        {:request_batch, requests} -> Enum.map(requests, read)
        request -> read.(request)
      end

    query_result(drive(resident, :resume, {token, {:ok, value}}), read)
  end

  defp query_result({:ok, _resident, {:raised, reason}}, _read), do: raise_kernel(reason)

  @doc "Reads one field of the resident state."
  @spec get(handle(), atom()) :: term()
  def get({:verified_kernel, 1, :session_state, resident}, field) when is_atom(field) do
    {:ok, _resident, {:value, value}} = drive(resident, :get, field)
    value
  end

  @doc "Applies one event to a resident state, or resumes a continuation."
  @spec step(
          handle() | token() | map(),
          map() | {:observed_time, integer()} | {:observed_config, term()}
        ) ::
          outcome(handle() | map())
  def step({:verified_kernel, 1, :session_state, resident}, event) when is_map(event),
    do: resident |> drive(:step, {event, prelude()}) |> outcome(:resident)

  def step({:verified_kernel, 1, :session, resident, token, mode}, {:observed_time, now})
      when is_integer(now),
      do: resident |> drive(:resume, {token, {:ok, now}}) |> outcome(mode)

  def step({:verified_kernel, 1, :session, resident, token, mode}, {:observed_config, value}),
    do: resident |> drive(:resume, {token, {:ok, value}}) |> outcome(mode)

  def step(state, event) when is_map(state) and is_map(event) do
    {:verified_kernel, 1, :session_state, resident} = open(state)
    resident |> drive(:step, event) |> outcome(:state)
  end

  # Configuration the kernel may ask for, with the kernel's own defaults. The
  # host answers these and the clock ahead of every call, so the common case
  # needs no continuation round trip and no replay of the computation.
  @config_keys [
    llm_failure_activation_cap: 3,
    runaway_unsettled_round_cap: 2,
    repeated_tool_result_cap: 5,
    input_round_cap: 120,
    compaction_threshold: nil
  ]

  @doc false
  def prelude do
    [
      {:ok_for, :time, now()}
      | Enum.map(@config_keys, fn {key, default} ->
          {:ok_for, {:config, :salix_agent, key}, Application.get_env(:salix_agent, key, default)}
        end)
    ]
  end

  @doc "Supplies clock and configuration observations until an outcome is final."
  def settle({:observe_time, token}),
    do: settle(step(token, {:observed_time, now()}))

  def settle({:observe_config, app, key, default, token}),
    do: settle(step(token, {:observed_config, Application.get_env(app, key, default)}))

  def settle(final), do: final

  defp handle(resident), do: {:verified_kernel, 1, :session_state, resident}

  defp outcome({:ok, resident, result}, mode) do
    case result do
      {:done} when mode == :resident ->
        {:done, handle(resident)}

      {:done} ->
        {:done, export(handle(resident))}

      {:value, value} ->
        {:value, value}

      {:failed, reason} ->
        {:failed, reason}

      {:observe, :time, token} ->
        {:observe_time, {:verified_kernel, 1, :session, resident, token, mode}}

      {:observe, {:config, app, key, default}, token} ->
        {:observe_config, app, key, default,
         {:verified_kernel, 1, :session, resident, token, mode}}

      {:raised, reason} ->
        raise_kernel(reason)
    end
  end

  defp drive(resident, operation, payload) do
    case SalixVerifiedKernel.invoke_session(resident, operation, payload) do
      {:ok, _next, _result} = ok ->
        ok

      {:error, :wire, code} ->
        raise ArgumentError, "invalid Session data: " <> code

      {:error, :session, "invalid_state"} ->
        raise ArgumentError,
              "invalid Session data: Session accepts pure ETF data, the State envelope, and MapSet data only"

      {:error, owner, code} ->
        raise "verified kernel #{owner}: #{code}"
    end
  end

  @doc false
  def raise_kernel({:schema, [message]}),
    do: raise(ArgumentError, "invalid Session data: " <> message)

  def raise_kernel({:argument, [message]}), do: raise(ArgumentError, message)
  def raise_kernel({:badmap, [value]}), do: raise(BadMapError, term: value)
  def raise_kernel({:badkey, [key, value]}), do: raise(KeyError, key: key, term: value)
  def raise_kernel({:badarith, []}), do: :erlang.error(:badarith)
  def raise_kernel({:badarg, _}), do: :erlang.error(:badarg)
  def raise_kernel({:function_clause, _}), do: raise(FunctionClauseError)
  def raise_kernel({:case_clause, [value]}), do: raise(CaseClauseError, term: value)

  def raise_kernel({:enum_map_tail, []}),
    do: raise(FunctionClauseError, module: Enum, function: :"-map/2-lists^map/1-1-", arity: 2)

  def raise_kernel({:enum_reduce_tail, []}),
    do:
      raise(FunctionClauseError, module: Enum, function: :"-reduce/3-lists^foldl/2-0-", arity: 3)

  def raise_kernel({:enum_filter_tail, []}),
    do: raise(FunctionClauseError, module: Enum, function: :filter_list, arity: 2)

  def raise_kernel(reason), do: raise("verified kernel: #{inspect(reason)}")

  @doc false
  def now_ms, do: now()

  # The host clock module; the umbrella configures SystemsClock so time facts
  # follow a test's virtual clock.
  defp now,
    do: Application.get_env(:salix_verified_kernel, :clock, System).system_time(:millisecond)
end
