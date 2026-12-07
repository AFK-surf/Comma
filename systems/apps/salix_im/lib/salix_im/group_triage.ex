defmodule SalixIM.GroupTriage do
  @moduledoc """
  Group chat triage: the Router of a Group reads the ambient messages of the
  group chats an admin chose and decides, once per debounce batch, to stay
  silent, add a reaction, reply to the newest message, or escalate it.

  This module is the platform-neutral core. Each platform is an adapter
  (`SalixIM.GroupTriage.Adapter`): `SalixIM.GroupTriage.LarkSuite` for
  Feishu and Lark, `SalixIM.GroupTriage.Telegram` for Telegram. An adapter
  turns a verified inbound group message into an ambient message
  (`store_ambient/6`), reads names and recent context, writes replies and
  reactions, and declares how it escalates (`thread_escalation`):

  * `:task_thread`: a Task of the Group's Task agent, bound to the message's
    thread (Feishu, Lark).
  * `:router_reply`: the message goes to the Router, which answers with its
    own tools (Telegram groups, which have no threads to bind).

  Slack triage (`SalixIM.Triage.*`) keeps its own ClickHouse patrol, run-fence,
  and freshness pipeline. Group triage shares the Swarm's `project`-scoped
  `triage_context_entries` knowledge store (`SalixIM.GroupTriage.Knowledge`,
  reading active `project` facts/decisions and proposing new/conflicting
  candidates as `proposed` after batch lease ownership is confirmed) and the
  unaddressed-message restraint policy (`SalixAgent.SlackParticipationPrompt`).

  `process_batch/2` evaluates one claimed batch and applies the decision. A
  reaction, reply or escalation runs only while the source and chat are still
  enabled and no later batch of the same thread is pending; otherwise the
  batch is `stale` and nothing is written to the chat.

  A Swarm whose Router runs on its CMFT machine has one public voice
  (`SalixIM.Ports.CmftVoice`): the batch goes to that Router with the
  platform's ingress metadata (`router_metadata/2`) and no evaluation runs;
  the Router decides whether to reply, react or stay silent. A CMFT mode that
  cannot be read leaves the batch claimed, and it is claimed again after its
  lease (`retry`); nothing is written to the chat.

  The evaluator is `SalixIM.Ports.GroupTriageEvaluator`
  (`:group_triage_evaluator`); the release binds the model call, which
  passes the batch's archive identity to `SalixAgent.LLM.complete/4`.
  """

  require Logger

  alias SalixIM.{GroupDirectory, ProviderConnects}
  alias SalixIM.GroupTriage.{Adapter, Knowledge}
  alias SalixStore.GroupTriage, as: Store

  @silence_reasons ~w(already_handled no_useful_addition insufficient_evidence ambient_chatter)
  @max_reply_bytes 4_000
  @max_title_bytes 200
  @max_prompt_bytes 8_000
  @max_team_field_bytes 500

  ## Intake

  @doc """
  Stores one ambient message (`message_id`, `sender_id`, `sender_name`,
  `text`, `sent_at_ms`) in its batch when the chat is watched. Adapters call
  it for a verified group message that is not for the Router. Always `:ok`.
  """
  @spec store_ambient(String.t(), String.t(), String.t(), String.t(), String.t(), map()) :: :ok
  def store_ambient(provider, tenant_id, connect_id, chat_id, thread_id, message) do
    case Store.active_source_for_chat(tenant_id, provider, connect_id, chat_id) do
      {:ok, %{source: source, chat: chat}} ->
        _ =
          Store.append_ambient_message(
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
  stored with `SalixStore.GroupTriage.complete_batch/4`. `opts`:
  `:evaluator`, `:now`, `:knowledge_scope`, `:context_reader`,
  `:context_writer`, and the adapters' test seams (`:task_delegator`,
  `:provider_call`, `:thread_binder`, `:router_handoff`).
  """
  @spec process_batch(map(), keyword()) :: map()
  def process_batch(batch, opts \\ []) do
    with {:ok, connect} <- connect(batch),
         true <- active?(batch) || {:stale, "source_disabled"},
         adapter = Adapter.for(batch.provider),
         {:ok, :triage} <- voice(batch, opts),
         batch = adapter.sender_names(batch, connect, opts),
         recent_context = adapter.recent_context(batch, connect, opts),
         expression_context = adapter.expression_context(batch, connect, recent_context, opts),
         team_context = team_context(batch),
         scope = Knowledge.resolve_scope(batch, opts),
         team_knowledge = Knowledge.read_for_batch(scope, batch, opts),
         {:ok, decision} <-
           evaluate(
             adapter,
             batch,
             recent_context,
             expression_context,
             team_context,
             team_knowledge,
             opts
           ),
         {:ok, decision} <- validate(decision, batch, adapter, expression_context) do
      outcome = apply_decision(adapter, batch, connect, decision, opts)

      outcome
      |> Map.put(:messages_json, batch.messages_json)
      |> maybe_attach_context_write(scope, batch, decision)
    else
      {:ok, :router} -> hand_to_router(batch, opts)
      {:retry, reason} -> %{state: "retry", reason_code: reason}
      {:stale, reason} -> %{state: "stale", reason_code: reason}
      {:error, code} when is_binary(code) -> %{state: "failed", error_code: code}
    end
  rescue
    exception ->
      Logger.warning("group_triage_batch_failed #{inspect(exception.__struct__)}")
      %{state: "failed", error_code: "internal_error"}
  end

  @doc """
  Persists validated `context_candidates` attached to an applied batch outcome.
  Called by `SalixIM.GroupTriage.Worker` only after
  `SalixStore.GroupTriage.complete_batch/4` confirms batch lease ownership.
  """
  @spec persist_context(map(), map(), keyword()) :: :ok
  def persist_context(batch, %{context_write: %{scope: scope, candidates: candidates}}, opts)
      when is_list(candidates) and candidates != [] do
    Knowledge.persist(scope, batch, candidates, opts)
  end

  def persist_context(_batch, _outcome, _opts), do: :ok

  defp voice(batch, opts) do
    port = Keyword.get(opts, :voice_port, SalixIM.Ports.CmftVoice)

    case port.triage_voice(batch.group_id) do
      {:ok, voice} when voice in [:router, :triage] -> {:ok, voice}
      _unavailable -> {:retry, "cmft_voice_unavailable"}
    end
  end

  # The Router answers with its own tools. The source id is the batch's (the
  # one a `:router_reply` escalation uses), so a retried batch hands it on once.
  # A newer batch of the thread does not supersede this one: each batch holds
  # only its own messages, and the Router, one session, reads both. The
  # outcome is recorded as a `delegate` to the Router, as a `:router_reply`
  # escalation is.
  defp hand_to_router(batch, opts) do
    adapter = Adapter.for(batch.provider)

    with {:ok, connect} <- connect(batch),
         true <- adapter.router_allowed?(batch, connect) || {:error, "chat_not_allowed"} do
      batch = adapter.sender_names(batch, connect, opts)
      metadata = adapter.router_metadata(batch, connect)
      source_id = "im_provider:#{batch.provider}:#{batch.connect_id}:triage:#{batch.id}"
      content = router_content(batch, adapter)

      result =
        case Keyword.get(opts, :router_handoff) do
          fun when is_function(fun, 4) ->
            fun.(batch.group_id, content, metadata, source_id)

          nil ->
            ProviderConnects.enqueue_group_router_im_provider_message(
              batch.group_id,
              content,
              metadata,
              source_id
            )
        end

      base = %{
        decision_kind: "delegate",
        task_title: "Router",
        messages_json: batch.messages_json
      }

      case result do
        {:ok, _queued} ->
          Map.merge(base, %{state: "applied", reason_code: "cmft_router"})

        # The Router's Group or connect is gone: no retry brings it back.
        {:error, reason} when reason in [:not_found, :router_not_configured, :invalid] ->
          Map.merge(base, %{state: "failed", error_code: "router_unavailable"})

        _transient ->
          %{state: "retry", reason_code: "router_handoff_unavailable"}
      end
    else
      {:error, code} when is_binary(code) ->
        %{state: "failed", decision_kind: "delegate", error_code: code}
    end
  end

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
    messages =
      batch.messages_json
      |> Enum.map(fn message ->
        sender = text(message["sender_name"]) |> then(&if(&1 == "", do: "someone", else: &1))

        "- #{sender} (#{text(message["sender_id"])}): #{text(message["text"])}" <>
          quoted_line(message)
      end)
      |> Enum.join("\n")
      |> bounded(@max_prompt_bytes)

    """
    #{batch.provider} group messages in #{text(batch.chat_name)} (#{batch.chat_id}) that did not mention you, oldest first:
    #{messages}

    Group triage hands them to you instead of answering: you are this swarm's only public voice in the chat. Decide whether to #{router_choices(adapter)}. For chatter, a personal plan or a message meant for someone else, send nothing. Answer only when your tools or knowledge add something useful, as a reply to the newest message.
    """
    |> String.trim()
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
    case Store.active_source_for_chat(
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

  defp evaluate(
         adapter,
         batch,
         recent_context,
         expression_context,
         team_context,
         team_knowledge,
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

    case evaluator.evaluate(request, identity(batch)) do
      {:ok, %{} = decision} -> {:ok, decision}
      _error -> {:error, "evaluation_failed"}
    end
  end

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
      session_id: "lark_suite_triage:#{batch.connect_id}:#{batch.id}",
      round_id: batch.id
    }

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

  defp apply_decision(adapter, batch, connect, decision, opts) do
    if fresh?(batch),
      do: effect(adapter, batch, connect, decision, opts),
      else: %{state: "stale", decision_kind: decision.kind, reason_code: "superseded"}
  end

  # A person may have written again, or an admin paused the chat, while the
  # model thought: then nothing is written to the chat.
  defp fresh?(batch), do: active?(batch) and not Store.newer_pending?(batch)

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

  # A `:task_thread` escalation answers the Task it made; a `:router_reply`
  # one answers `:ok` once the Router has the message.
  defp effect(adapter, batch, connect, %{kind: "delegate"} = decision, opts) do
    base = %{decision_kind: "delegate", task_title: decision.task_title}

    case adapter.escalate(batch, connect, decision, opts) do
      {:ok, conversation_id} when is_binary(conversation_id) ->
        Map.merge(base, %{state: "applied", task_conversation_id: conversation_id})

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
