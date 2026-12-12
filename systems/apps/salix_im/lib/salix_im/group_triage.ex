defmodule SalixIM.GroupTriage do
  @moduledoc """
  Group chat triage: the Router of a Group reads the ambient messages of the
  group chats an admin chose and decides, once per debounce batch, to stay
  silent, add a reaction, reply to the newest message, or escalate it.

  This module is the platform-neutral core. Each platform is an adapter
  (`SalixIM.GroupTriage.Adapter`): `SalixIM.GroupTriage.LarkSuite` for
  Feishu and Lark, `SalixIM.GroupTriage.Telegram` for Telegram,
  `SalixIM.GroupTriage.Slack` for Slack (per tenant, in place of the older
  Slack triage). Slack keeps its records in its own tables
  (`SalixStore.SlackGroupTriage`, `store/1`). An adapter
  turns a verified inbound group message into an ambient message
  (`store_ambient/6`), reads names and recent context, writes replies and
  reactions, and declares how it escalates (`thread_escalation`):

  * `:task_thread`: a private, read-only investigation Task
    (`SalixIM.GroupTriageTask`, Feishu, Lark and Slack), once
    `:group_triage_private_investigation` is on (a second step after the
    release reaches every node; off, the delegation stays silent). Nothing
    is written to the chat when it starts; its Worker's substantive result
    comes back to the batch, which answers the newest message's thread only
    after the chat is read again (`process_batch/2`), and stays silent
    otherwise.
  * `:router_reply`: the message goes to the Router, which answers with its
    own tools (Telegram groups, which have no threads to bind).

  The older Slack triage (`SalixIM.Triage.*`) keeps its own ClickHouse
  patrol, run-fence, and freshness pipeline for the tenants not on Slack
  group triage. Group triage shares the Swarm's `project`-scoped
  `triage_context_entries` knowledge store (`SalixIM.GroupTriage.Knowledge`,
  reading active `project` facts/decisions and proposing new/conflicting
  candidates after batch lease ownership is confirmed; only explicit facts
  that conflict with nothing take effect, nothing else is kept).

  `process_batch/2` evaluates one claimed batch and applies the decision. A
  reaction, reply or escalation runs only while the source and chat are still
  enabled, no batch of the same thread holds a newer message
  (`superseded?/1` of the batch's store), and the adapter, reading the chat
  again, finds the newest message unchanged and nobody writing after it
  (`current?/3`); otherwise the batch is `stale` and nothing is written to
  the chat.

  A Swarm whose Router runs on its CMFT machine has one public voice
  (`SalixIM.Ports.CmftVoice`): the batch goes to that Router with the
  platform's ingress metadata (`router_metadata/2`) and no evaluation runs;
  the Router decides whether to reply, react or stay silent. A CMFT mode that
  cannot be read leaves the batch claimed, and it is claimed again after its
  lease (`retry`); nothing is written to the chat.

  An AI colleague's Group (`operator` on the Group record; `SalixIM.Ports.CmftVoice`
  answers `:lead` on probation, `:operator` once confirmed, or `:router` on full
  CMFT) wakes only for batches whose triggering human senders all prove
  `:internal_only` under `SalixIM.OperatorAudience` (bot-only batches fail
  closed as `:unknown`). Before reading recent chat context, coordination
  state, or calling the evaluator (and before handing off to a full-CMFT
  `:router`), an `:external` sender settles `state: "applied", decision_kind:
  "silence", reason_code: "external_chat"`, and an `:unknown` sender settles
  `reason_code: "audience_unknown"`, with zero evaluator calls and zero Router
  input. For cloud `:lead` and `:operator` Groups, group triage only listens:
  the evaluator answers `silence` or `wake` (`"mode" => "operator_wake"`), with
  no expression context and no team knowledge, and any other answer fails the
  batch. Nothing is written to the chat, no investigation starts, and the team's
  knowledge store is neither read nor written. A wake-up goes to the Router only
  after the chat is read again (`router_allowed?/2`, `current?/3`), the audience
  re-check still proves `:internal_only` (otherwise `stale/audience_changed` with
  zero Router input), the voice last read before the grant is still `:lead` or
  `:operator`, and the grant's locked statement sees no newer batch of the thread
  (`confirm_send_authority/2` with `check_superseded: true`; the voice read and
  that statement are two reads, not one transaction). It reaches the Router as an
  unaddressed input (`assigned: false`: no Feishu or Lark receipt reaction or
  progress card) with the batch's messages and the facts read at the hand-off:
  probation (`:lead`) and the state of a still.fail session on the thread. The
  Router decides whether to answer under its own instructions
  (`BridgeForTeams.Operators`), on probation and once confirmed; outbound IM
  writes are additionally gated by `SalixIM.Provider`.

  A batch of a Group that speaks through group triage (`:triage`) reads the
  voice again before each write to the chat (`grant/2`), before an
  investigation's answer and before its knowledge is stored
  (`persist_context/3`): when the last such read before one of these sees
  `:lead`, `:operator` or `:paused`, nothing is written to the chat and
  nothing is stored. An effect granted before that read may still finish. An
  unreadable voice at the knowledge write drops the candidates and does not
  run the settled batch again.

  An adapter may keep a batch silent before evaluation, or tell the evaluator
  of other work on the thread (`coordination/3`: a still.fail session on a
  Slack thread): for ordinary `:triage`, only in a chat without outside
  members; for an AI colleague (`:lead`/`:operator`), whenever all triggering
  human senders in the batch prove `:internal_only` (internal evaluation and
  Router-handoff input only, never posted directly to the chat).

  The evaluator is `SalixIM.Ports.GroupTriageEvaluator`
  (`:group_triage_evaluator`); the release binds the model call, which
  passes the batch's archive identity to `SalixAgent.LLM.complete/4`.
  """

  require Logger

  alias SalixIM.{GroupDirectory, OperatorAudience, ProviderConnects}
  alias SalixIM.GroupTriage.{Adapter, Knowledge}

  @silence_reasons ~w(already_handled no_useful_addition insufficient_evidence ambient_chatter)
  @max_reply_bytes 4_000
  @max_title_bytes 200
  @max_prompt_bytes 8_000
  @max_team_field_bytes 500
  # A settled investigation answers only while its chat is still on the topic.
  @max_investigation_age_ms 15 * 60_000
  # Bound transient evaluation retries to one lease cycle (120s): a batch that
  # fails transiently on its first claim retries once after lease expiry, and
  # fails terminally if it still fails once past this window.
  @evaluation_retry_window_ms 120_000
  # Hard pre-evaluation age cap (2 * 120s lease): even if the Worker kills the
  # task at 90s on two claims without completing the batch, the third claim is
  # past 240s and fails terminally before calling the evaluator again.
  @max_evaluation_age_ms 240_000

  @doc "The store of `provider`'s batches: Slack's own tables, or the shared Feishu, Lark and Telegram ones."
  @spec store(String.t()) :: module()
  def store("slack"), do: SalixStore.SlackGroupTriage
  def store(_provider), do: SalixStore.GroupTriage

  ## Intake

  @doc """
  Stores one ambient message (`message_id`, `sender_id`, `sender_name`,
  `text`, `sent_at_ms`) in its batch when the chat is watched. Adapters call
  it for a verified group message that is not for the Router. Always `:ok`.
  """
  @spec store_ambient(String.t(), String.t(), String.t(), String.t(), String.t(), map()) :: :ok
  def store_ambient(provider, tenant_id, connect_id, chat_id, thread_id, message) do
    store = store(provider)

    case store.active_source_for_chat(tenant_id, provider, connect_id, chat_id) do
      {:ok, %{source: source, chat: chat}} ->
        _ =
          store.append_ambient_message(
            %{
              tenant_id: tenant_id,
              provider: provider,
              group_id: source.group_id,
              connect_id: connect_id,
              router_agent_id: source.router_agent_id,
              chat_id: chat_id,
              chat_name: chat.chat_name,
              thread_key: thread_id
            },
            message
          )

        :ok

      _not_watched ->
        :ok
    end
  end

  ## Evaluation and effects

  @doc """
  Evaluates one claimed batch and applies its decision. Returns the outcome
  stored with `complete_batch/4` of the batch's store (`store/1`). `opts`:
  `:evaluator`, `:now`, `:knowledge_scope`, `:context_reader`,
  `:context_writer`, and the adapters' test seams (`:task_delegator`,
  `:provider_call`, `:router_handoff`). A `delegate` batch whose private
  investigation settled with a draft (`investigation_ready`) is not evaluated
  again: the draft is sent only after the chat is read again, within
  #{div(@max_investigation_age_ms, 60_000)} minutes of its newest message.
  """
  @spec process_batch(map(), keyword()) :: map()
  def process_batch(batch, opts \\ []) do
    with {:ok, connect} <- connect(batch),
         :ok <- rollout(batch),
         {:ok, voice} <- voice(batch, opts),
         {:ok, operator?} <- operator_group_for_batch(batch, voice) do
      case batch do
        %{decision_kind: "delegate", reason_code: "investigation_ready"} ->
          answer_investigation(batch, connect, voice, operator?, opts)

        _new_batch ->
          dispatch_new_batch(batch, connect, voice, operator?, opts)
      end
    else
      other -> batch_outcome(batch, other)
    end
  rescue
    exception ->
      if investigation_ready?(batch) do
        Logger.warning("group_triage_investigation_failed #{inspect(exception.__struct__)}")
        %{state: "failed", decision_kind: "delegate", error_code: "internal_error"}
      else
        Logger.warning("group_triage_batch_failed #{inspect(exception.__struct__)}")
        %{state: "failed", error_code: "internal_error"}
      end
  end

  defp dispatch_new_batch(batch, connect, voice, operator?, opts) do
    with true <- active?(batch) || {:stale, "source_disabled"} do
      adapter = Adapter.for(batch.provider)

      case voice do
        :triage when operator? ->
          %{state: "stale", reason_code: "operator"}

        :triage ->
          process_triage_batch(adapter, batch, connect, opts)

        voice when voice in [:lead, :operator] ->
          process_operator_batch(adapter, batch, connect, opts)

        :router ->
          hand_to_router(batch, opts, operator?: operator?)

        # A paused AI colleague reads nothing and says nothing.
        :paused ->
          silence(batch, "paused")
      end
    else
      other -> outcome(batch, other)
    end
  end

  defp process_triage_batch(adapter, batch, connect, opts) do
    with {:ok, session} <- coordination(adapter, batch, connect, opts),
         batch = adapter.sender_names(batch, connect, opts),
         recent_context = adapter.recent_context(batch, connect, opts),
         expression_context = adapter.expression_context(batch, connect, recent_context, opts),
         # Only a chat known to have no outside members hears the team's
         # description and project knowledge, through a reply or a delegated
         # Task's prompt, or adds to it. Read once; the delegation reuses it.
         external? = adapter.external_chat?(batch, connect, opts),
         opts = Keyword.put(opts, :external_chat, external?),
         team_context = if(external?, do: nil, else: team_context(batch)),
         scope = if(external?, do: :none, else: Knowledge.resolve_scope(batch, opts)),
         team_knowledge = Knowledge.read_for_batch(scope, batch, opts),
         # Other work on the thread is the team's own state: a chat with
         # outside members never hears of it.
         session = if(external?, do: nil, else: session),
         {:ok, decision} <-
           evaluate(
             adapter,
             batch,
             recent_context,
             expression_context,
             team_context,
             team_knowledge,
             session,
             opts
           ),
         {:ok, decision} <-
           validate_triage_decision(decision, batch, adapter, expression_context) do
      adapter
      |> apply_decision(batch, connect, decision, opts)
      |> Map.put(:messages_json, batch.messages_json)
      |> maybe_attach_context_write(scope, batch, decision)
    else
      other -> outcome(batch, other)
    end
  end

  # An AI colleague's Group (`:lead` on probation, `:operator` confirmed) has
  # one brain: the Router, and wakes only when every triggering sender in the
  # batch is proven `:internal_only`. Sender audience is checked before reading
  # context or calling the evaluator, and checked again before handing off to
  # the Router.
  defp process_operator_batch(adapter, batch, connect, opts) do
    with :ok <- require_operator_internal_before_eval(adapter, batch, connect, opts),
         {:ok, session} <- coordination(adapter, batch, connect, opts),
         batch = adapter.sender_names(batch, connect, opts),
         recent_context = adapter.recent_context(batch, connect, opts),
         team_context = team_context(batch),
         {:ok, decision} <-
           evaluate_wake(batch, recent_context, team_context, session, opts),
         :wake <- validate_wake_decision(decision, batch),
         true <- adapter.router_allowed?(batch, connect) || {:error, "chat_not_allowed"},
         :ok <- stored_fresh(batch),
         true <- adapter.current?(batch, connect, opts) || {:stale, "target_changed"},
         :ok <- require_operator_internal_before_handoff(adapter, batch, connect, opts),
         {:ok, current_voice} <- grant_operator_handoff(batch, opts) do
      content = operator_wake_content(batch, adapter, current_voice, session)

      base = %{
        decision_kind: "delegate",
        task_title: "Router",
        messages_json: batch.messages_json
      }

      # `assigned: false`: nobody asked the Router, so Feishu and Lark add no
      # receipt reaction and no progress card.
      case enqueue_router(adapter, batch, connect, content, opts, assigned: false) do
        {:ok, _queued} ->
          Map.merge(base, %{state: "applied", reason_code: "operator_wake"})

        {:error, {:ignored, :swarm_paused}} ->
          %{state: "stale", decision_kind: "delegate", reason_code: "paused"}

        {:error, {:ignored, reason}} when reason in [:external_chat, :audience_unknown] ->
          %{state: "stale", decision_kind: "delegate", reason_code: "audience_changed"}

        {:error, reason} when reason in [:not_found, :router_not_configured, :invalid] ->
          Map.merge(base, %{state: "failed", error_code: "router_unavailable"})

        _transient ->
          %{state: "retry", reason_code: "router_handoff_unavailable"}
      end
    else
      {:silence, _reason} = silence ->
        outcome(batch, silence)

      {:stale, reason} ->
        %{state: "stale", decision_kind: "delegate", reason_code: reason}

      other ->
        outcome(batch, other)
    end
  end

  defp operator_group_for_batch(_batch, :paused), do: {:ok, false}

  defp operator_group_for_batch(batch, voice) do
    case OperatorAudience.fetch_group_operator_status(batch.group_id, batch.tenant_id) do
      {:ok, operator?, _group} ->
        {:ok, operator? or voice in [:lead, :operator]}

      # Fail closed: an unreadable or missing Group record never falls back to
      # ordinary Swarm behavior. `:not_found` terminates cleanly without
      # reading context, evaluating, or infinite retry.
      {:error, :not_found} ->
        {:error, "group_unavailable"}

      {:error, _reason} ->
        {:retry, "group_unavailable"}
    end
  end

  defp operator_audience(adapter, batch, connect, opts) do
    if function_exported?(adapter, :operator_audience, 3) do
      adapter.operator_audience(batch, connect, opts)
    else
      OperatorAudience.classify_conversation(connect, batch.chat_id)
    end
  end

  defp require_operator_internal_before_eval(adapter, batch, connect, opts) do
    case operator_audience(adapter, batch, connect, opts) do
      :internal_only -> :ok
      other -> {:silence, OperatorAudience.triage_reason_code(other)}
    end
  end

  defp require_operator_internal_before_handoff(adapter, batch, connect, opts) do
    case operator_audience(adapter, batch, connect, opts) do
      :internal_only -> :ok
      _other -> {:stale, "audience_changed"}
    end
  end

  defp silence(batch, reason),
    do: %{
      state: "applied",
      decision_kind: "silence",
      reason_code: reason,
      messages_json: batch.messages_json
    }

  defp outcome(batch, {:silence, reason}), do: silence(batch, reason)
  defp outcome(_batch, {:retry, reason}), do: %{state: "retry", reason_code: reason}
  defp outcome(_batch, {:stale, reason}), do: %{state: "stale", reason_code: reason}

  defp outcome(_batch, {:error, code}) when is_binary(code),
    do: %{state: "failed", error_code: code}

  defp investigation_ready?(%{decision_kind: "delegate", reason_code: "investigation_ready"}),
    do: true

  defp investigation_ready?(_batch), do: false

  defp investigation_base(batch) do
    %{
      decision_kind: "delegate",
      task_title: batch.task_title,
      task_conversation_id: batch.task_conversation_id,
      reply_text: batch.reply_text
    }
  end

  defp batch_outcome(batch, {:retry, reason}), do: outcome(batch, {:retry, reason})

  defp batch_outcome(batch, other) do
    result = outcome(batch, other)

    if investigation_ready?(batch),
      do: Map.merge(investigation_base(batch), result),
      else: result
  end

  @doc """
  Persists validated `context_candidates` attached to an applied batch outcome.
  Called by `SalixIM.GroupTriage.Worker` only after
  `complete_batch/4` of the batch's store confirms batch lease ownership, and
  only while the Group still speaks through group triage (`:triage`).
  """
  @spec persist_context(map(), map(), keyword()) :: :ok
  def persist_context(batch, %{context_write: %{scope: scope, candidates: candidates}}, opts)
      when is_list(candidates) and candidates != [] do
    # A Group that became an AI colleague's (or paused) since the batch was
    # evaluated keeps nothing; an unreadable voice or Group drops the
    # candidates too. The settled batch is not run again.
    if voice(batch, opts) == {:ok, :triage} and
         match?(
           {:ok, false, _},
           OperatorAudience.fetch_group_operator_status(batch.group_id, batch.tenant_id)
         ),
       do: Knowledge.persist(scope, batch, candidates, opts),
       else: :ok
  end

  def persist_context(_batch, _outcome, _opts), do: :ok

  # The private investigation of a `delegate` batch settled with a draft reply
  # (`SalixIM.GroupTriageTask`). It is not evaluated again: the draft is sent
  # only while the chat still waits for it, and the batch is `stale` otherwise.
  defp answer_investigation(batch, connect, voice, operator?, opts) do
    base = investigation_base(batch)
    adapter = Adapter.for(batch.provider)

    with :ok <- investigation_admission(voice, operator?),
         true <- recent?(batch, opts) || {:stale, "investigation_expired"},
         internal? = investigation_external(batch, opts) != true,
         :ok <- still_waiting(adapter, batch, connect, opts, "reply", internal?),
         :ok <- grant(batch, opts) do
      case adapter.reply(batch, connect, batch.reply_text, opts) do
        {:ok, _sent} ->
          Map.merge(base, %{
            state: "applied",
            decision_kind: "reply",
            reason_code: "investigation_replied"
          })

        {:error, _reason} ->
          Map.merge(base, %{state: "failed", error_code: "provider_error"})
      end
    else
      other -> batch_outcome(batch, other)
    end
  end

  defp investigation_admission(:triage, false), do: :ok
  defp investigation_admission(:paused, _operator?), do: {:stale, "paused"}
  defp investigation_admission(:router, _operator?), do: {:stale, "cmft_router"}

  defp investigation_admission(voice, operator?)
       when operator? or voice in [:lead, :operator],
       do: {:stale, "operator"}

  # Whether the investigation's Task was made for a chat with outside members
  # (`metadata.group_triage.external`): then its draft holds nothing of the
  # team's own and may go to such a chat. Anything else, an unreadable Task
  # included, means the chat must still be internal when the draft is sent.
  defp investigation_external(batch, opts) do
    Keyword.get_lazy(opts, :investigation_external, fn ->
      case SalixIM.Conversations.get_group_conversation_record(
             batch.group_id,
             batch.task_conversation_id
           ) do
        {:ok, %{} = task} -> get_in(task, ["metadata", "group_triage", "external"])
        _unreadable -> nil
      end
    end)
  rescue
    _exception -> nil
  end

  # Whether the batch's provider still serves its tenant (Slack group
  # triage, per tenant): `:ok`, `{:stale, "rollout_disabled"}`, or a retry
  # while that cannot be read. Nothing is written either way.
  defp rollout(batch) do
    case store(batch.provider).rollout_status(batch.tenant_id) do
      {:ok, true} -> :ok
      {:ok, false} -> {:stale, "rollout_disabled"}
      _unavailable -> {:retry, "rollout_unavailable"}
    end
  end

  defp recent?(batch, opts) do
    now_ms =
      case Keyword.get(opts, :now) do
        %DateTime{} = now -> DateTime.to_unix(now, :millisecond)
        _none -> SystemsClock.system_time(:millisecond)
      end

    now_ms - batch.latest_message_at_ms <= @max_investigation_age_ms
  end

  defp voice(batch, opts) do
    port = Keyword.get(opts, :voice_port, SalixIM.Ports.CmftVoice)

    case port.triage_voice(batch.group_id) do
      {:ok, voice} when voice in [:router, :triage, :lead, :operator, :paused] -> {:ok, voice}
      _unavailable -> {:retry, "cmft_voice_unavailable"}
    end
  end

  # The Router answers with its own tools. The source id is the batch's (the
  # one a `:router_reply` escalation uses), so a retried batch hands it on once.
  # A newer batch of the thread does not supersede this one: each batch holds
  # only its own messages, and the Router, one session, reads both. The
  # outcome is recorded as a `delegate` to the Router, as a `:router_reply`
  # escalation is.
  defp hand_to_router(batch, opts, handoff_opts) do
    adapter = Adapter.for(batch.provider)
    operator? = Keyword.get(handoff_opts, :operator?, false)

    with {:ok, connect} <- connect(batch),
         :ok <-
           if(operator?,
             do: require_operator_internal_before_eval(adapter, batch, connect, opts),
             else: :ok
           ),
         true <- adapter.router_allowed?(batch, connect) || {:error, "chat_not_allowed"},
         batch = adapter.sender_names(batch, connect, opts),
         # After the slow reads, one locked statement grants the hand-off:
         # the claim is still this node's, the source still answers, and the
         # tenant still is on the rollout.
         :ok <-
           if(operator?,
             do: require_operator_internal_before_handoff(adapter, batch, connect, opts),
             else: :ok
           ),
         :ok <- grant_handoff(batch, opts) do
      result = enqueue_router(adapter, batch, connect, router_content(batch, adapter), opts, [])

      base = %{
        decision_kind: "delegate",
        task_title: "Router",
        messages_json: batch.messages_json
      }

      case result do
        {:ok, _queued} ->
          Map.merge(base, %{state: "applied", reason_code: "cmft_router"})

        {:error, {:ignored, :swarm_paused}} ->
          %{state: "stale", decision_kind: "delegate", reason_code: "paused"}

        {:error, {:ignored, reason}} when reason in [:external_chat, :audience_unknown] ->
          %{state: "stale", decision_kind: "delegate", reason_code: "audience_changed"}

        # The Router's Group or connect is gone: no retry brings it back.
        {:error, reason} when reason in [:not_found, :router_not_configured, :invalid] ->
          Map.merge(base, %{state: "failed", error_code: "router_unavailable"})

        _transient ->
          %{state: "retry", reason_code: "router_handoff_unavailable"}
      end
    else
      {:silence, _reason} = silence ->
        outcome(batch, silence)

      {:error, code} when is_binary(code) ->
        %{state: "failed", decision_kind: "delegate", error_code: code}

      {:stale, reason} ->
        %{state: "stale", decision_kind: "delegate", reason_code: reason}

      {:retry, reason} ->
        %{state: "retry", reason_code: reason}
    end
  end

  defp grant_handoff(batch, opts) do
    with :ok <- rollout(batch),
         true <- active?(batch) || {:stale, "source_disabled"},
         :ok <- not_paused(batch, opts) do
      case store(batch.provider).confirm_send_authority(
             batch,
             Keyword.take(opts, [:now]) ++ [handoff: true]
           ) do
        :ok ->
          :ok

        :refused ->
          with :ok <- rollout(batch),
               true <- active?(batch) || {:stale, "source_disabled"},
               do: {:stale, "lease_lost"}
      end
    end
  end

  # The batch's messages go to the Router as one provider input. Its source id
  # is the batch's (the one a `:router_reply` escalation uses), so a retried
  # batch reaches one Router session once. `enqueue_opts` go to
  # `ProviderConnects.enqueue_group_router_im_provider_message/5`.
  defp enqueue_router(adapter, batch, connect, content, opts, enqueue_opts) do
    metadata = adapter.router_metadata(batch, connect)
    source_id = "im_provider:#{batch.provider}:#{batch.connect_id}:triage:#{batch.id}"

    case Keyword.get(opts, :router_handoff) do
      fun when is_function(fun, 5) ->
        fun.(batch.group_id, content, metadata, source_id, enqueue_opts)

      fun when is_function(fun, 4) ->
        fun.(batch.group_id, content, metadata, source_id)

      nil ->
        ProviderConnects.enqueue_group_router_im_provider_message(
          batch.group_id,
          content,
          metadata,
          source_id,
          enqueue_opts
        )
    end
  end

  # The last check before an AI colleague's wake-up: who speaks is read live
  # (still `:lead` or `:operator`, the one the hand-off states), then one
  # locked statement grants the hand-off: the claim is still this node's, the
  # source still answers, and no newer batch of the thread is stored.
  defp grant_operator_handoff(batch, opts) do
    with :ok <- rollout(batch),
         true <- active?(batch) || {:stale, "source_disabled"},
         {:ok, current_voice} <- operator_voice(batch, opts) do
      case store(batch.provider).confirm_send_authority(
             batch,
             Keyword.take(opts, [:now]) ++ [handoff: true, check_superseded: true]
           ) do
        :ok -> {:ok, current_voice}
        :refused -> with(:ok <- stored_fresh(batch), do: {:stale, "lease_lost"})
      end
    end
  end

  defp operator_voice(batch, opts) do
    case voice(batch, opts) do
      {:ok, voice} when voice in [:lead, :operator] -> {:ok, voice}
      {:ok, :paused} -> {:stale, "paused"}
      {:ok, :router} -> {:stale, "cmft_router"}
      {:ok, :triage} -> {:stale, "voice_changed"}
      {:retry, _reason} = retry -> retry
    end
  end

  # What an AI colleague's Router hears when it is woken: the batch's messages
  # (the target first in the budget, then the earlier ones nearest first,
  # shown oldest first) and the facts read live at the hand-off. No draft and
  # no steps: how to ask the lead is in the Router's own instructions.
  defp operator_wake_content(batch, adapter, current_voice, session) do
    facts =
      [
        current_voice == :lead &&
          "Status from CFT at handoff: you are currently on probation (follow your probation rules).",
        if(is_map(session), do: session_fact(session))
      ]
      |> Enum.filter(&is_binary/1)

    header =
      "#{batch.provider} group messages in #{text(batch.chat_name)} (#{batch.chat_id}) that did not mention you (target message: #{batch.target_message_id}), oldest first:"

    footer =
      "Group triage woke you for these messages; nobody asked you. Decide under your own instructions whether to #{router_choices(adapter)}.#{Enum.map_join(facts, "", &("\n" <> &1))}"

    # The whole message stays within the budget: the three newlines join
    # header, messages and footer.
    budget = max(@max_prompt_bytes - byte_size(header) - byte_size(footer) - 3, 0)
    String.trim(header <> "\n" <> wake_messages(batch, budget) <> "\n\n" <> footer)
  end

  defp session_fact(session) do
    waits =
      case text(session["waits_for"]) do
        "" -> ""
        kind -> "; waiting on #{kind}"
      end

    "Thread coordination: a teammate's still.fail session is on this thread (state: #{text(session["state"])}#{waits}). Do not take over its work; if people ask about progress or why it is stuck, share only this state briefly."
  end

  @earlier_truncated "[earlier messages truncated]"
  @truncated " [truncated]"

  # The target message (the batch's newest) always shows, cut and marked when
  # it alone is too long; the earlier ones fill what is left, nearest first.
  defp wake_messages(%{messages_json: []}, _budget), do: ""

  defp wake_messages(batch, budget) do
    lines = Enum.map(batch.messages_json, &wake_line(&1, batch.provider))

    index =
      Enum.find_index(batch.messages_json, &(&1["message_id"] == batch.target_message_id)) ||
        length(lines) - 1

    {earlier, [target | _later]} = Enum.split(lines, max(index, 0))

    target_budget =
      if earlier == [],
        do: budget,
        else: max(budget - byte_size(@earlier_truncated) - 1, 0)

    target =
      cond do
        byte_size(target) <= target_budget ->
          target

        target_budget >= byte_size(@truncated) ->
          bounded(target, target_budget - byte_size(@truncated)) <> @truncated

        true ->
          bounded(@truncated, target_budget)
      end

    left = budget - byte_size(target)
    cost = fn line -> byte_size(line) + 1 end

    if Enum.sum(Enum.map(earlier, cost)) <= left do
      Enum.join(earlier ++ [target], "\n")
    else
      kept =
        earlier
        |> Enum.reverse()
        |> Enum.reduce_while({[], left - byte_size(@earlier_truncated) - 1}, fn line,
                                                                                {acc, room} ->
          if cost.(line) <= room,
            do: {:cont, {[line | acc], room - cost.(line)}},
            else: {:halt, {acc, room}}
        end)
        |> elem(0)

      Enum.join([@earlier_truncated | kept] ++ [target], "\n")
    end
  end

  defp wake_line(message, provider) do
    sender = text(message["sender_name"]) |> then(&if(&1 == "", do: "someone", else: &1))
    app = if app_sender?(message, provider), do: " [bot/app]", else: ""

    "- #{text(message["message_id"])} #{sender} (#{text(message["sender_id"])})#{app}: #{text(message["text"])}" <>
      quoted_line(message)
  end

  # Slack ingress records who wrote (`sender_type`); a batch stored before it
  # did names an app or bot by an id that is no Slack user id.
  defp app_sender?(%{"sender_type" => "app"}, _provider), do: true
  defp app_sender?(%{"sender_type" => "user"}, _provider), do: false

  defp app_sender?(message, "slack"),
    do: not Regex.match?(~r/^[UW][A-Z0-9]+$/, text(message["sender_id"]))

  defp app_sender?(_message, _provider), do: false

  defp quoted_line(%{"reply_to" => %{"text" => quoted} = reply_to}) when is_binary(quoted) do
    case text(quoted) do
      "" ->
        ""

      body ->
        sender = text(reply_to["sender_name"]) |> then(&if(&1 == "", do: "someone", else: &1))
        "\n  (quoting #{sender}, context only: #{body})"
    end
  end

  defp quoted_line(_message), do: ""

  defp router_content(batch, adapter) do
    messages = router_content_messages(batch)

    """
    #{batch.provider} group messages in #{text(batch.chat_name)} (#{batch.chat_id}) that did not mention you, oldest first:
    #{messages}

    Group triage hands them to you instead of answering: you are this swarm's only public voice in the chat. Decide whether to #{router_choices(adapter)}. For chatter, a personal plan or a message meant for someone else, send nothing. Answer only when your tools or knowledge add something useful, as a reply to the newest message.
    """
    |> String.trim()
  end

  defp router_content_messages(batch) do
    batch.messages_json
    |> Enum.map(fn message ->
      sender = text(message["sender_name"]) |> then(&if(&1 == "", do: "someone", else: &1))

      "- #{sender} (#{text(message["sender_id"])}): #{text(message["text"])}" <>
        quoted_line(message)
    end)
    |> Enum.join("\n")
    |> bounded(@max_prompt_bytes)
  end

  defp router_choices(adapter) do
    if adapter.router_reacts?(),
      do: "reply to the newest message, react to it, or send nothing",
      else: "reply to the newest message or send nothing"
  end

  defp connect(batch) do
    case ProviderConnects.get_active_connect_by_id(
           batch.group_id,
           batch.connect_id,
           batch.provider
         ) do
      {:ok, %{"tenant_id" => tenant_id} = connect} when tenant_id == batch.tenant_id ->
        {:ok, connect}

      _missing ->
        {:error, "connect_unavailable"}
    end
  end

  defp active?(batch) do
    case store(batch.provider).active_source_for_chat(
           batch.tenant_id,
           batch.provider,
           batch.connect_id,
           batch.chat_id
         ) do
      {:ok, %{source: %{router_agent_id: router}}} -> router == batch.router_agent_id
      _inactive -> false
    end
  end

  defp team_context(batch) do
    case GroupDirectory.get_group(batch.group_id, batch.tenant_id) do
      {:ok, %{} = group} ->
        ctx =
          %{}
          |> maybe_put_text("name", group["name"], @max_team_field_bytes)
          |> maybe_put_text("description", group["description"], @max_team_field_bytes)

        if map_size(ctx) > 0, do: ctx, else: nil

      _unavailable ->
        nil
    end
  rescue
    _exception -> nil
  catch
    _kind, _reason -> nil
  end

  defp maybe_put_text(map, key, value, max_bytes) do
    case text(value) do
      "" -> map
      present -> Map.put(map, key, bounded(present, max_bytes))
    end
  end

  # Whether other work already answers the thread (`coordination/3`, an
  # optional adapter callback): `{:silence, reason}` keeps the batch silent
  # with no evaluation, `{:ok, session}` gives the evaluator its state.
  defp coordination(adapter, batch, connect, opts) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :coordination, 3),
      do: adapter.coordination(batch, connect, opts),
      else: {:ok, nil}
  end

  defp evaluate(
         adapter,
         batch,
         recent_context,
         expression_context,
         team_context,
         team_knowledge,
         session,
         opts
       ) do
    evaluator =
      Keyword.get_lazy(opts, :evaluator, fn ->
        SystemsRuntime.get_env(:salix_im, :group_triage_evaluator, __MODULE__.Unconfigured)
      end)

    caps =
      adapter.capabilities()
      |> Map.new(fn {key, value} ->
        {Atom.to_string(key), if(is_atom(value), do: Atom.to_string(value), else: value)}
      end)

    request =
      %{
        "provider" => batch.provider,
        "capabilities" => caps,
        "chat_name" => batch.chat_name,
        "in_thread" => batch.thread_key != "",
        "target_message_id" => batch.target_message_id,
        "recent_context" => recent_context,
        "messages" => Enum.map(batch.messages_json, &evaluator_message/1),
        "allowed_emoji" => List.wrap(expression_context["allowed_emojis"]),
        "expression_context" => expression_context,
        "silence_reasons" => @silence_reasons
      }
      |> then(&if(is_map(team_context), do: Map.put(&1, "team_context", team_context), else: &1))
      |> then(fn req ->
        if team_knowledge != [], do: Map.put(req, "team_knowledge", team_knowledge), else: req
      end)
      |> then(&if(is_map(session), do: Map.put(&1, "stillfail_session", session), else: &1))

    if evaluation_expired?(batch, opts) do
      record_evaluation_failure(batch, "triage", :evaluation_expired, "failed")
      {:error, "evaluation_failed"}
    else
      evaluator.evaluate(request, identity(batch))
      |> handle_evaluation_result(batch, "triage", opts)
    end
  end

  # An AI colleague's batch asks only whether to wake its Router: no
  # expression context, no team knowledge.
  defp evaluate_wake(batch, recent_context, team_context, session, opts) do
    evaluator =
      Keyword.get_lazy(opts, :evaluator, fn ->
        SystemsRuntime.get_env(:salix_im, :group_triage_evaluator, __MODULE__.Unconfigured)
      end)

    request =
      %{
        "mode" => "operator_wake",
        "provider" => batch.provider,
        "chat_name" => batch.chat_name,
        "in_thread" => batch.thread_key != "",
        "target_message_id" => batch.target_message_id,
        "recent_context" => recent_context,
        "messages" => Enum.map(batch.messages_json, &evaluator_message/1),
        "silence_reasons" => @silence_reasons
      }
      |> then(&if(is_map(team_context), do: Map.put(&1, "team_context", team_context), else: &1))
      |> then(&if(is_map(session), do: Map.put(&1, "stillfail_session", session), else: &1))

    if evaluation_expired?(batch, opts) do
      record_evaluation_failure(batch, "operator_wake", :evaluation_expired, "failed")
      {:error, "evaluation_failed"}
    else
      evaluator.evaluate(request, identity(batch))
      |> handle_evaluation_result(batch, "operator_wake", opts)
    end
  end

  defp handle_evaluation_result({:ok, %{} = decision}, _batch, _mode, _opts),
    do: {:ok, decision}

  defp handle_evaluation_result({:error, :invalid_model_answer}, batch, mode, _opts) do
    record_evaluation_failure(batch, mode, :invalid_model_answer, "failed")
    {:error, "invalid_decision"}
  end

  defp handle_evaluation_result({:error, :evaluator_unconfigured}, batch, mode, _opts) do
    record_evaluation_failure(batch, mode, :evaluator_unconfigured, "failed")
    {:error, "evaluation_failed"}
  end

  defp handle_evaluation_result({:error, reason}, batch, mode, opts)
       when reason in [:model_failed, :model_unavailable, :unexpected_model_result] do
    if within_evaluation_retry_window?(batch, opts) do
      record_evaluation_failure(batch, mode, reason, "retry")
      {:retry, "evaluation_failed"}
    else
      record_evaluation_failure(batch, mode, reason, "failed")
      {:error, "evaluation_failed"}
    end
  end

  defp handle_evaluation_result(_other, batch, mode, _opts) do
    record_evaluation_failure(batch, mode, :other, "failed")
    {:error, "evaluation_failed"}
  end

  defp validate_triage_decision(decision, batch, adapter, expression_context) do
    case validate(decision, batch, adapter, expression_context) do
      {:ok, _valid} = ok ->
        ok

      {:error, "invalid_decision"} = error ->
        record_evaluation_failure(batch, "triage", :invalid_decision, "failed")
        error
    end
  end

  defp validate_wake_decision(decision, batch) do
    case validate_wake(decision) do
      {:error, "invalid_decision"} = error ->
        record_evaluation_failure(batch, "operator_wake", :invalid_decision, "failed")
        error

      other ->
        other
    end
  end

  defp within_evaluation_retry_window?(batch, opts) do
    case batch_age_ms(batch, opts) do
      {:ok, age_ms} -> age_ms <= @evaluation_retry_window_ms
      :error -> false
    end
  end

  defp evaluation_expired?(batch, opts) do
    case batch_age_ms(batch, opts) do
      {:ok, age_ms} -> age_ms > @max_evaluation_age_ms
      :error -> false
    end
  end

  defp batch_age_ms(batch, opts) do
    now =
      case Keyword.get(opts, :now) do
        %DateTime{} = dt -> dt
        %NaiveDateTime{} = ndt -> DateTime.from_naive!(ndt, "Etc/UTC")
        _none -> SystemsClock.utc_now()
      end

    case Map.get(batch, :inserted_at) do
      %DateTime{} = inserted_at ->
        {:ok, DateTime.diff(now, inserted_at, :millisecond)}

      %NaiveDateTime{} = inserted_at ->
        inserted_dt = DateTime.from_naive!(inserted_at, "Etc/UTC")
        {:ok, DateTime.diff(now, inserted_dt, :millisecond)}

      _missing_or_invalid ->
        :error
    end
  end

  defp record_evaluation_failure(batch, mode, reason_tag, outcome) do
    Logger.warning(
      "group_triage_evaluation_failed provider=#{batch.provider} group_id=#{batch.group_id} batch_id=#{Map.get(batch, :id)} mode=#{mode} reason=#{reason_tag} outcome=#{outcome}"
    )

    SystemsRuntime.Telemetry.execute(
      [:salix, :group_triage, :evaluation_failed],
      %{count: 1},
      %{
        provider: batch.provider,
        mode: mode,
        reason: reason_tag,
        outcome: outcome
      }
    )
  end

  # Only `{"kind":"wake"}`, or `{"kind":"silence","reason_code":...}` with a
  # known reason and no other field; anything else (a reply, a reaction, a
  # delegation, an extra field, a broken answer) fails the batch.
  defp validate_wake(%{"kind" => "wake"} = decision) when map_size(decision) == 1, do: :wake

  defp validate_wake(%{"kind" => "silence", "reason_code" => reason} = decision)
       when map_size(decision) == 2 and is_binary(reason) and reason in @silence_reasons,
       do: {:silence, reason}

  defp validate_wake(_decision), do: {:error, "invalid_decision"}

  # A message that quotes an earlier one names it; the quoted text is in
  # `recent_context` when the adapter has it.
  defp evaluator_message(message) do
    taken = Map.take(message, ~w(message_id sender_name text sent_at_ms))

    case message["reply_to"] do
      %{"message_id" => id} when is_binary(id) and id != "" ->
        Map.put(taken, "reply_to_message_id", id)

      _none ->
        taken
    end
  end

  @doc "The archive identity of a batch's model call (`SalixAgent.LLM.complete/4`)."
  @spec identity(map()) :: map()
  def identity(batch),
    do: %{
      tenant_id: batch.tenant_id,
      group_id: batch.group_id,
      agent_id: batch.router_agent_id,
      session_id: "#{session_prefix(Map.get(batch, :provider))}:#{batch.connect_id}:#{batch.id}",
      round_id: batch.id
    }

  defp session_prefix("slack"), do: "slack_group_triage"
  defp session_prefix(_provider), do: "lark_suite_triage"

  @doc false
  def validate(decision), do: validate(decision, nil, nil, nil)

  @doc false
  def validate(decision, batch), do: validate(decision, batch, nil, nil)

  @doc false
  def validate(%{"kind" => "silence"} = decision, batch, _adapter, _expression_context) do
    reason = text(decision["reason_code"])

    if reason in @silence_reasons do
      {:ok,
       %{
         kind: "silence",
         reason_code: reason,
         context_candidates: validated_candidates(decision, batch)
       }}
    else
      {:error, "invalid_decision"}
    end
  end

  def validate(%{"kind" => "reaction"} = decision, batch, adapter, expression_context) do
    resolved =
      if is_atom(adapter) and not is_nil(adapter) and is_map(expression_context) do
        adapter.resolve_emoji(expression_context, decision["emoji_type"])
      else
        default_ctx = %{"allowed_emojis" => SalixIM.GroupTriage.LarkSuite.standard_emojis()}
        SalixIM.GroupTriage.LarkSuite.resolve_emoji(default_ctx, decision["emoji_type"])
      end

    case resolved do
      {:ok, emoji} ->
        {:ok,
         %{
           kind: "reaction",
           emoji_type: emoji,
           context_candidates: validated_candidates(decision, batch)
         }}

      :error ->
        {:error, "invalid_decision"}
    end
  end

  def validate(%{"kind" => "reply"} = decision, batch, _adapter, _expression_context) do
    reply = text(decision["text"])

    if reply != "" and byte_size(reply) <= @max_reply_bytes do
      {:ok,
       %{
         kind: "reply",
         text: reply,
         context_candidates: validated_candidates(decision, batch)
       }}
    else
      {:error, "invalid_decision"}
    end
  end

  def validate(%{"kind" => "delegate"} = decision, batch, _adapter, _expression_context) do
    title = text(decision["task_title"])
    prompt = text(decision["task_prompt"])

    if title != "" and prompt != "" and byte_size(title) <= @max_title_bytes and
         byte_size(prompt) <= @max_prompt_bytes do
      {:ok,
       %{
         kind: "delegate",
         task_title: title,
         task_prompt: prompt,
         context_candidates: validated_candidates(decision, batch)
       }}
    else
      {:error, "invalid_decision"}
    end
  end

  def validate(_decision, _batch, _adapter, _expression_context), do: {:error, "invalid_decision"}

  defp validated_candidates(decision, batch), do: Knowledge.validate_candidates(decision, batch)

  defp maybe_attach_context_write(
         %{state: "applied"} = outcome,
         {:ok, %{project_id: _, agent_id: _}} = scope,
         batch,
         %{kind: kind, context_candidates: [_ | _] = candidates}
       ) do
    if kind != "silence" or active?(batch),
      do: Map.put(outcome, :context_write, %{scope: scope, candidates: candidates}),
      else: outcome
  end

  defp maybe_attach_context_write(outcome, _scope, _batch, _decision), do: outcome

  defp apply_decision(_adapter, _batch, _connect, %{kind: "silence", reason_code: reason}, _opts),
    do: %{state: "applied", decision_kind: "silence", reason_code: reason}

  # A reply written while the chat read as internal may hold the team's own
  # context: it goes out only while the chat still reads as internal.
  defp apply_decision(adapter, batch, connect, decision, opts) do
    internal_reply? = decision.kind == "reply" and Keyword.get(opts, :external_chat) == false

    case fresh(adapter, batch, connect, opts, decision.kind, internal_reply?) do
      :ok ->
        effect(adapter, batch, connect, decision, opts)

      {:stale, reason} ->
        %{state: "stale", decision_kind: decision.kind, reason_code: reason}

      {:retry, reason} ->
        %{state: "retry", reason_code: reason}

      {:error, code} when is_binary(code) ->
        %{state: "failed", decision_kind: decision.kind, error_code: code}
    end
  end

  # A person may have written again, deleted or edited the message, or an
  # admin paused the chat, while the model thought: then nothing is written to
  # the chat. The store is read first and the chat itself next (a private
  # investigation writes nothing to the chat when it starts: its answer reads
  # the chat again, `answer_investigation/2`). After that slow read, one
  # locked statement grants the write (`confirm_send_authority/2`), so
  # a pause that committed meanwhile wins.
  defp fresh(adapter, batch, connect, opts, kind, require_internal?) do
    with :ok <- still_waiting(adapter, batch, connect, opts, kind, require_internal?),
         do: grant(batch, opts)
  end

  # The reads of `fresh/6` without its grant: the chat still waits for this
  # answer.
  defp still_waiting(adapter, batch, connect, opts, kind, require_internal?) do
    with :ok <- stored_fresh(batch),
         true <-
           (kind == "delegate" or adapter.current?(batch, connect, opts)) ||
             {:stale, "target_changed"},
         true <-
           (not require_internal? or not adapter.external_chat?(batch, connect, opts)) ||
             {:stale, "audience_changed"} do
      :ok
    end
  end

  # The last check before a write to the chat: who speaks is read again (a
  # pause, or the Group becoming an AI colleague's, while the model thought
  # stales the batch), then one locked statement grants the write.
  defp grant(batch, opts) do
    with :ok <- still_triage(batch, opts) do
      case store(batch.provider).confirm_send_authority(batch, Keyword.take(opts, [:now])) do
        :ok -> :ok
        :refused -> with(:ok <- stored_fresh(batch), do: {:stale, "lease_lost"})
      end
    end
  end

  defp still_triage(batch, opts) do
    case voice(batch, opts) do
      {:ok, :triage} ->
        case operator_group_for_batch(batch, :triage) do
          {:ok, false} -> :ok
          {:ok, true} -> {:stale, "operator"}
          {:error, code} -> {:error, code}
          {:retry, reason} -> {:retry, reason}
        end

      {:ok, :paused} ->
        {:stale, "paused"}

      {:ok, voice} when voice in [:lead, :operator] ->
        {:stale, "operator"}

      {:ok, :router} ->
        {:stale, "cmft_router"}

      {:retry, _reason} = retry ->
        retry
    end
  end

  defp not_paused(batch, opts) do
    case voice(batch, opts) do
      {:ok, :paused} -> {:stale, "paused"}
      {:ok, _voice} -> :ok
      {:retry, _reason} = retry -> retry
    end
  end

  defp stored_fresh(batch) do
    with :ok <- rollout(batch), do: stored_fresh_source(batch)
  end

  defp stored_fresh_source(batch) do
    cond do
      not active?(batch) -> {:stale, "source_disabled"}
      store(batch.provider).superseded?(batch) -> {:stale, "superseded"}
      true -> :ok
    end
  end

  defp effect(adapter, batch, connect, %{kind: "reaction", emoji_type: emoji}, opts) do
    case adapter.react(batch, connect, emoji, opts) do
      {:ok, _reaction} ->
        %{state: "applied", decision_kind: "reaction", reaction_emoji: emoji}

      {:error, _reason} ->
        %{
          state: "failed",
          decision_kind: "reaction",
          reaction_emoji: emoji,
          error_code: "provider_error"
        }
    end
  end

  defp effect(adapter, batch, connect, %{kind: "reply", text: reply}, opts) do
    case adapter.reply(batch, connect, reply, opts) do
      {:ok, _sent} ->
        %{state: "applied", decision_kind: "reply", reply_text: reply}

      {:error, _reason} ->
        %{
          state: "failed",
          decision_kind: "reply",
          reply_text: reply,
          error_code: "provider_error"
        }
    end
  end

  # A `:task_thread` escalation answers the private investigation Task it
  # made, and the batch stays `investigating` until that Task settles it
  # (`SalixIM.GroupTriageTask`); a `:router_reply` one answers `:ok` once the
  # Router has the message.
  defp effect(adapter, batch, connect, %{kind: "delegate"} = decision, opts) do
    base = %{decision_kind: "delegate", task_title: decision.task_title}

    if adapter.capabilities().thread_escalation == :task_thread and
         not private_investigation?(opts),
       do: Map.merge(base, %{state: "applied", reason_code: "investigation_off"}),
       else: escalate(adapter, batch, connect, decision, opts, base)
  end

  # Private investigations start only once every node of the release runs
  # this code (`:group_triage_private_investigation`, off by default): a node
  # of the previous release would evaluate a draft again, and its delegation
  # posts a receipt and binds the thread. Off, a delegation stays silent.
  defp private_investigation?(opts) do
    Keyword.get_lazy(opts, :private_investigation, fn ->
      SystemsRuntime.get_env(:salix_im, :group_triage_private_investigation, false) == true
    end)
  end

  defp escalate(adapter, batch, connect, decision, opts, base) do
    case adapter.escalate(batch, connect, decision, opts) do
      {:ok, conversation_id} when is_binary(conversation_id) ->
        Map.merge(base, %{
          state: "applied",
          reason_code: "investigating",
          task_conversation_id: conversation_id
        })

      :ok ->
        Map.put(base, :state, "applied")

      {:error, :worker_unavailable} ->
        Map.merge(base, %{state: "applied", reason_code: "worker_unavailable"})

      _error ->
        Map.merge(base, %{state: "failed", error_code: "delegation_failed"})
    end
  end

  @doc false
  def text(value) when is_binary(value), do: String.trim(value)
  def text(value) when is_integer(value), do: Integer.to_string(value)
  def text(_value), do: ""

  @doc false
  def bounded(value, max) when is_binary(value) do
    if byte_size(value) <= max,
      do: value,
      else: value |> binary_part(0, max) |> String.chunk(:valid) |> hd()
  end

  def bounded(_value, _max), do: ""

  defmodule Unconfigured do
    @moduledoc false
    def evaluate(_request, _identity), do: {:error, :evaluator_unconfigured}
  end
end
