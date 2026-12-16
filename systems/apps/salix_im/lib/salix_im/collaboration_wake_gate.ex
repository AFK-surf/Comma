defmodule SalixIM.CollaborationWakeGate do
  @moduledoc """
  Lightweight, fail-closed pre-wake gate for Collaborative Tasks.

  Unmentioned user messages in an active Collaborative Task commit immediately
  with `metadata.context_only: true` and reach the Worker session as `no_wake`
  context. This module debounces bursts on `SystemsClock` (both when the Worker
  is idle and while it is busy, so mid-task instructions are evaluated and
  queued without waiting for a long turn to end), enforces bounded
  per-conversation rate limits and a bounded task pool
  (`SalixIM.CollaborationWakeGateTasks`), and invokes
  `SalixIM.Ports.CollaborationWakeGate`.

  A line that calls the Worker by name without `@` (`addressed_by_name?/1`:
  "comma 来个规划", "Comma，帮我…", "draft it, Comma") is as plainly for it as a
  tag: its debounce fires at once, it spends none of the per-window evaluations,
  and the request carries `addressed_by_name: true`, which the classifier port
  answers `:wake` without asking a model. It still wakes through the
  `collaboration.wake` event below, never as a host command.

  When the classifier returns `:wake` and the actor-side fence still holds, the
  Conversation owner appends one invisible system `app_event` (`collaboration.wake`)
  whose `metadata.context_only` is `true` and whose `:agent_input` sets
  `no_wake: false` with a system `trusted_origin`. That combination:

    * wakes the Worker (`SalixIM.ConversationSource` reads `no_wake` from
      `:agent_input`, after staging prior `no_wake` context messages in strict
      `seq` order),
    * keeps `SalixIM.CollaborationCommand.host_command?/1` false for pure
      gate-woken rounds without breaking a concurrent explicit host `@Comma`
      command, and
    * keeps `SalixIM.TaskWorkerWatch` from nudging the Worker if it decides
      nothing was asked of it and settles silently (`no_reply: true`).
  """

  alias SalixIM.{ConversationMessage, Ports}
  alias SystemsRuntime.Proc

  @task_supervisor SalixIM.CollaborationWakeGateTasks
  @event_type "collaboration.wake"

  @default_debounce_ms 1_500
  @default_max_wait_ms 5_000
  @default_rate_window_ms 300_000
  @default_max_evals_per_window 12
  @default_max_wakes_per_window 6
  @max_context_messages 8
  @max_new_messages 8
  @max_text_chars 400
  @max_tail_chars 300
  @max_title_chars 160
  @max_name_chars 64
  @max_attachments 5

  @wake_notice """
               [System notice, not written by a participant] No one tagged you with @Comma, but the latest messages in this Task look addressed to you. Read the recent context messages above and decide on your own whether a reply is needed. Answer only what is asked of you, in the language of the chat, without mentioning this notice or asking participants to send a standalone @Comma message. When you reply with im_api.internal.send_message, set reply_to_message_id to the exact message_id of the participant's message you are answering (from its Inbound message source metadata) so the thread quote clearly shows which participant's message you are replying to. If on reading them nothing is actually asked of you, end the turn silently with end_turn outcome=done and no_reply=true. This notice is not a host command: host-only actions still need the host to name you.
               """
               |> String.trim()

  defstruct pending_debounce: nil,
            evaluated_watermark_seq: 0,
            lifecycle_epoch: 0,
            inflight_token: nil,
            inflight_worker_busy?: false,
            inflight_target_seq: nil,
            eval_timestamps: [],
            wake_timestamps: [],
            next_token: 1

  @type t :: %__MODULE__{}

  @spec event_type() :: String.t()
  def event_type, do: @event_type

  @spec task_supervisor() :: atom()
  def task_supervisor, do: @task_supervisor

  @spec enabled?() :: boolean()
  def enabled? do
    SystemsRuntime.get_env(:salix_im, :collaboration_wake_gate_enabled, false) == true and
      is_atom(SystemsRuntime.get_env(:salix_im, :collaboration_wake_gate_mod)) and
      not is_nil(SystemsRuntime.get_env(:salix_im, :collaboration_wake_gate_mod))
  end

  @spec new(non_neg_integer()) :: t()
  def new(watermark_seq \\ 0) when is_integer(watermark_seq) and watermark_seq >= 0,
    do: %__MODULE__{evaluated_watermark_seq: watermark_seq}

  @doc "Cancel any pending debounce timer and clear transient gate state."
  @spec reset(t() | nil) :: t() | nil
  def reset(nil), do: nil

  def reset(%__MODULE__{} = gate) do
    cancel_debounce(gate)
    clear_transient(gate)
  end

  @doc "Invalidate pending and in-flight evaluations when Task status changes."
  @spec on_status_change(t() | nil) :: t() | nil
  def on_status_change(nil), do: nil

  def on_status_change(%__MODULE__{} = gate) do
    gate
    |> cancel_debounce()
    |> clear_transient()
    |> Map.update!(:lifecycle_epoch, &(&1 + 1))
  end

  @doc """
  Advance gate state when a message is durably inserted into a Collaborative Task.
  """
  @spec observe_message(t() | nil, map(), map(), pid()) :: t()
  def observe_message(gate, conversation, message, owner_pid)
      when is_map(conversation) and is_map(message) do
    gate = gate || new()
    seq = message["seq"]

    cond do
      not is_integer(seq) ->
        gate

      conversation["status"] != "active" ->
        gate |> cancel_debounce() |> clear_transient()

      get_in(message, ["metadata", "event_type"]) == @event_type ->
        gate = cancel_debounce(gate)

        %{
          gate
          | pending_debounce: nil,
            evaluated_watermark_seq: max(gate.evaluated_watermark_seq, seq)
        }

      worker_authored?(conversation, message) ->
        gate =
          if not is_nil(gate.inflight_token) and not gate.inflight_worker_busy? do
            %{
              gate
              | inflight_token: nil,
                inflight_worker_busy?: false,
                inflight_target_seq: nil,
                evaluated_watermark_seq:
                  max(gate.evaluated_watermark_seq, gate.inflight_target_seq || 0)
            }
          else
            gate
          end

        cond do
          is_map(gate.pending_debounce) ->
            # Keep a waiting user batch armed so the Worker's new message is included in its context.
            arm_debounce(gate, seq, owner_pid)

          not is_nil(gate.inflight_token) ->
            # Keep a busy-dispatched in-flight evaluation intact across Worker progress replies.
            gate

          true ->
            %{gate | evaluated_watermark_seq: max(gate.evaluated_watermark_seq, seq)}
        end

      user_authored?(message) and get_in(message, ["metadata", "context_only"]) != true ->
        gate = cancel_debounce(gate)

        %{
          gate
          | pending_debounce: nil,
            inflight_token: nil,
            inflight_worker_busy?: false,
            inflight_target_seq: nil,
            evaluated_watermark_seq: max(gate.evaluated_watermark_seq, seq)
        }

      user_authored?(message) and get_in(message, ["metadata", "context_only"]) == true ->
        arm_debounce(gate, seq, owner_pid, addressed_by_name?(message))

      true ->
        gate
    end
  end

  @doc """
  Handle a fired debounce timer. Returns `{:dispatch, token, target_seq, split_seq, gate}`
  or `{:skip, gate}`. Dispatches both when the Worker is idle and while it is
  busy so mid-task instructions are evaluated and queued promptly.
  """
  @spec on_debounce_fire(t() | nil, pos_integer(), map(), boolean(), pid()) ::
          {:dispatch, pos_integer(), pos_integer(), non_neg_integer(), t()} | {:skip, t() | nil}
  def on_debounce_fire(gate, token, conversation, worker_busy?, owner_pid \\ Proc.self())

  def on_debounce_fire(nil, _token, _conversation, _worker_busy?, _owner_pid), do: {:skip, nil}

  def on_debounce_fire(%__MODULE__{} = gate, token, conversation, worker_busy?, _owner_pid) do
    case gate.pending_debounce do
      %{token: ^token, target_seq: target_seq} = pending ->
        addressed? = Map.get(pending, :addressed, false)
        now = monotonic_ms()
        # The batch leaves the timer here: each branch below dispatches or drops it.
        gate = %{gate | pending_debounce: nil}
        recent_evals = prune_window(gate.eval_timestamps, now)
        recent_wakes = prune_window(gate.wake_timestamps, now)
        gate = %{gate | eval_timestamps: recent_evals, wake_timestamps: recent_wakes}

        cond do
          conversation["status"] != "active" ->
            {:skip, clear_transient(gate)}

          # A line that calls the Worker by name asks no model: it spends no evaluation.
          not addressed? and length(recent_evals) >= max_evals_per_window() ->
            {:skip, gate}

          length(recent_wakes) >= max_wakes_per_window() ->
            {:skip, gate}

          true ->
            eval_token = gate.next_token

            gate = %{
              gate
              | inflight_token: eval_token,
                inflight_worker_busy?: worker_busy? == true,
                inflight_target_seq: target_seq,
                eval_timestamps: if(addressed?, do: recent_evals, else: [now | recent_evals]),
                next_token: eval_token + 1
            }

            {:dispatch, eval_token, target_seq, gate.evaluated_watermark_seq, gate}
        end

      _stale ->
        {:skip, gate}
    end
  end

  @doc """
  Handle an asynchronous evaluation result. Validates token, fence, and recent
  Conversation state before authorizing a wake append.
  """
  @spec on_eval_result(
          t() | nil,
          pos_integer(),
          map(),
          {:ok, :wake | :silence} | {:error, term()},
          map(),
          [map()]
        ) ::
          {:wake, [String.t()], t()} | {:noop, t() | nil}
  def on_eval_result(nil, _token, _fence, _outcome, _conversation, _messages), do: {:noop, nil}

  def on_eval_result(%__MODULE__{} = gate, token, fence, outcome, conversation, messages) do
    if gate.inflight_token != token do
      {:noop, gate}
    else
      gate = %{
        gate
        | inflight_token: nil,
          inflight_worker_busy?: false,
          inflight_target_seq: nil
      }

      target_seq = fence.target_seq

      case outcome do
        {:ok, :wake} ->
          now = monotonic_ms()
          recent_wakes = prune_window(gate.wake_timestamps, now)
          gate = %{gate | wake_timestamps: recent_wakes}

          cond do
            conversation["status"] != "active" ->
              {:noop, gate}

            Map.get(fence, :lifecycle_epoch, gate.lifecycle_epoch) != gate.lifecycle_epoch ->
              {:noop, gate}

            length(recent_wakes) >= max_wakes_per_window() ->
              {:noop, gate}

            superseded_after?(
              messages,
              target_seq,
              conversation,
              Map.get(fence, :worker_busy?, false)
            ) ->
              {:noop, gate}

            true ->
              triggered_ids =
                case Map.get(fence, :triggered_ids) do
                  ids when is_list(ids) and ids != [] -> ids
                  _ -> candidate_message_ids(messages, fence.split_seq, target_seq)
                end

              if triggered_ids == [] do
                {:noop, gate}
              else
                gate = %{
                  gate
                  | evaluated_watermark_seq: max(gate.evaluated_watermark_seq, target_seq),
                    wake_timestamps: [now | recent_wakes]
                }

                {:wake, triggered_ids, gate}
              end
          end

        {:ok, :silence} ->
          {:noop,
           %{gate | evaluated_watermark_seq: max(gate.evaluated_watermark_seq, target_seq)}}

        {:error, _reason} ->
          {:noop, gate}
      end
    end
  end

  @doc """
  Start an async evaluation under the bounded `SalixIM.CollaborationWakeGateTasks`
  pool. Accepts either a pre-built request map or a zero-arity builder function
  (used when archived history must be hydrated off the actor process). Never
  blocks or crashes the owner; drops silently when saturated.
  """
  @spec start_evaluation(
          pid(),
          pos_integer(),
          map(),
          map() | (-> {:ok, map()} | {:ok, map(), [String.t()]} | :empty | {:error, term()}),
          map()
        ) :: :ok | :saturated
  def start_evaluation(owner_pid, eval_token, fence, request_or_fun, identity)
      when (is_map(request_or_fun) or is_function(request_or_fun, 0)) and is_map(identity) do
    run = fn ->
      {resolved_fence, outcome} =
        try do
          case resolve_request(request_or_fun) do
            {:ok, request, triggered_ids} ->
              {Map.put(fence, :triggered_ids, triggered_ids),
               Ports.CollaborationWakeGate.evaluate(request, identity)}

            {:ok, request} ->
              {fence, Ports.CollaborationWakeGate.evaluate(request, identity)}

            :empty ->
              {fence, {:error, :empty}}

            {:error, reason} ->
              {fence, {:error, reason}}
          end
        rescue
          _exception -> {fence, {:error, :gate_exception}}
        catch
          _kind, _reason -> {fence, {:error, :gate_exit}}
        end

      Proc.send(owner_pid, {:collaboration_wake_gate_result, eval_token, resolved_fence, outcome})
    end

    case SystemsRuntime.TaskSupervisor.start_child(@task_supervisor, run) do
      {:ok, _pid} -> :ok
      {:error, :max_children} -> :saturated
      {:error, _reason} -> :saturated
    end
  catch
    :exit, _reason -> :saturated
  end

  defp resolve_request(request) when is_map(request), do: {:ok, request}
  defp resolve_request(fun) when is_function(fun, 0), do: fun.()

  @doc "Check whether the Worker session is currently active (`SessionActivity.state == \"active\"`)."
  @spec worker_busy?(String.t() | nil, String.t() | nil) :: boolean()
  def worker_busy?(worker_agent_id, session_id)
      when is_binary(worker_agent_id) and worker_agent_id != "" and
             is_binary(session_id) and session_id != "" do
    case Ports.SessionActivity.get(worker_agent_id, session_id) do
      {:ok, %{"state" => "active"}} -> true
      _other -> false
    end
  rescue
    _exception -> false
  catch
    _kind, _reason -> false
  end

  def worker_busy?(_worker_agent_id, _session_id), do: false

  @doc """
  Build the structured, bounded classification payload from recent Conversation
  messages. Uses opaque participant IDs (`p1`, `p2`, …) so a participant cannot
  spoof the assistant identity via display name.

  `addressed_by_name` is true when the gate fired the batch as addressed (`addressed?`) or any
  message of the batch calls the Worker by name, also one cut from `new_messages`: a batch
  that spent no evaluation never asks the model.
  """
  @spec build_request(
          map(),
          [map()],
          pos_integer(),
          non_neg_integer(),
          boolean(),
          integer(),
          boolean()
        ) :: {:ok, map()} | :empty
  def build_request(
        conversation,
        messages,
        target_seq,
        split_seq,
        worker_busy?,
        now_ms,
        addressed? \\ false
      )
      when is_map(conversation) and is_list(messages) and is_integer(target_seq) do
    visible =
      messages
      |> Enum.filter(fn m ->
        m["kind"] == "message" and
          is_integer(m["seq"]) and m["seq"] <= target_seq and
          not ConversationMessage.internal_delivery?(m)
      end)
      |> Enum.sort_by(& &1["seq"])

    batch =
      Enum.filter(visible, fn m ->
        m["seq"] > split_seq and user_authored?(m) and
          get_in(m, ["metadata", "context_only"]) == true
      end)

    new_msgs = Enum.take(batch, -@max_new_messages)

    if new_msgs == [] do
      :empty
    else
      batch_seqs = MapSet.new(batch, & &1["seq"])

      context_msgs =
        visible
        |> Enum.reject(&MapSet.member?(batch_seqs, &1["seq"]))
        |> Enum.take(-@max_context_messages)

      {participants, id_map} = build_participants(conversation, context_msgs ++ new_msgs)

      last_assistant =
        visible
        |> Enum.filter(&worker_authored?(conversation, &1))
        |> List.last()

      assistant_last_message =
        case last_assistant do
          nil ->
            nil

          msg ->
            tail =
              msg
              |> ConversationMessage.visible_text()
              |> String.trim()
              |> tail_slice(@max_tail_chars)

            %{
              "age_s" => age_seconds(now_ms, msg["created_at"]),
              "asked_or_proposed" => asked_or_proposed?(tail),
              "text_tail" => tail
            }
        end

      msg_author_by_id =
        Map.new(visible, fn m ->
          {m["message_id"], sender_key(conversation, m, id_map)}
        end)

      request = %{
        "addressed_by_name" => addressed? or Enum.any?(batch, &addressed_by_name?/1),
        "assistant" =>
          %{
            "names" => ["Comma", "Worker"],
            "state" => if(worker_busy?, do: "working", else: "idle")
          }
          |> then(fn map ->
            if is_map(assistant_last_message),
              do: Map.put(map, "last_message", assistant_last_message),
              else: map
          end),
        "task_title" => slice_text(conversation["title"], @max_title_chars),
        "participants" => participants,
        "recent_context" =>
          Enum.map(context_msgs, &format_context_message(conversation, &1, id_map, now_ms)),
        "new_messages" =>
          Enum.map(
            new_msgs,
            &format_new_message(conversation, &1, id_map, msg_author_by_id, now_ms)
          )
      }

      {:ok, request}
    end
  end

  @doc """
  Build the invisible system `app_event` attributes appended by `ConversationActor`
  when the gate decides `:wake`.
  """
  @spec wake_message_attrs(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          pos_integer(),
          [String.t()]
        ) :: map()
  def wake_message_attrs(
        group_id,
        conversation_id,
        worker_pid,
        generation,
        target_seq,
        triggered_ids
      ) do
    wake_key = "collab-wake:#{conversation_id}:#{generation}:#{target_seq}"
    bounded_triggered_ids = Enum.take(triggered_ids, @max_new_messages)

    %{
      "actor_type" => "system",
      "kind" => "app_event",
      "content" => [],
      "idempotency_key" => wake_key,
      "source_message_id" => wake_key,
      "metadata" => %{
        "event_type" => @event_type,
        "context_only" => true,
        "wake_up_to_seq" => target_seq,
        "triggered_message_ids" => bounded_triggered_ids
      },
      "delivery_filter" => %{"participant_ids" => [worker_pid]},
      :agent_input => %{
        role: "user",
        content: @wake_notice,
        no_wake: false,
        trusted_origin: %{
          "provider" => "collaboration_wake_gate",
          "source_actor_type" => "system",
          "conversation_kind" => "agent_task",
          "conversation_id" => conversation_id,
          "agent_group_id" => group_id,
          "triggered_message_ids" => bounded_triggered_ids
        }
      }
    }
  end

  @doc """
  Stamp the server-generated canonical `message_id` onto a `collaboration.wake`
  record's `:agent_input` `trusted_origin` right after `ConversationMessage.build/3`.
  """
  @spec stamp_trusted_origin_message_id(map()) :: map()
  def stamp_trusted_origin_message_id(
        %{
          "message_id" => message_id,
          "metadata" => %{"event_type" => @event_type},
          "agent_input" => %{trusted_origin: %{} = origin} = input
        } = rec
      )
      when is_binary(message_id) and message_id != "" do
    Map.put(
      rec,
      "agent_input",
      Map.put(input, :trusted_origin, Map.put(origin, "message_id", message_id))
    )
  end

  def stamp_trusted_origin_message_id(rec), do: rec

  # A line that opens by calling the Worker "Comma" (after an optional "hey"/"嘿"), or ends with ", Comma": addressed
  # to it as plainly as a tag. Only "Comma" ("worker" is an everyday English word), and only as a word of its own:
  # not `comma.surf`, `comma/cue`, `comma-cli`, `# Comma 周报`, "我们用的是 Comma". A line with any `@` or `＠` is
  # left to the classifier: it names someone (a tagged `@Comma` is a mention already, and a forwarded one is `＠Comma`).
  @addressed_by_name ~r/^\s*(?:(?:hey|hi|ok)[\s,，]+|[嘿喂][\s,，]*)?comma(?=$|[\s,，：!！?？。;；、]|:(?=$|\s|[\p{Han}\p{Hiragana}\p{Katakana}])|[\p{Han}\p{Hiragana}\p{Katakana}])|[,，]\s*comma[\s.。!！?？~～]*$/iu

  @doc """
  Whether a participant's message (or its text) calls the Worker by name without `@`. Reads the whole visible text,
  past any leading `>` quote lines.
  """
  @spec addressed_by_name?(map() | String.t()) :: boolean()
  def addressed_by_name?(%{} = message),
    do: addressed_by_name?(ConversationMessage.visible_text(message))

  def addressed_by_name?(text) when is_binary(text) do
    body =
      text
      |> String.split("\n")
      |> Enum.drop_while(&quoted_or_blank?/1)
      |> Enum.join("\n")
      |> String.trim()

    not String.contains?(body, ["@", "＠"]) and Regex.match?(@addressed_by_name, body)
  end

  def addressed_by_name?(_other), do: false

  defp quoted_or_blank?(line),
    do: String.trim(line) == "" or String.starts_with?(String.trim_leading(line), ">")

  @doc false
  @question_or_proposal_re ~r/[?？]|(?:吗|呢|要不要|是否|确认|还是|请提供|请把|发给我|上传)|(?:\b(?:please confirm|should i|would you like|which option|let me know|go ahead|upload|share the file)\b)/iu
  def asked_or_proposed?(text) when is_binary(text) and text != "",
    do: Regex.match?(@question_or_proposal_re, text)

  def asked_or_proposed?(_text), do: false

  # ---- internal helpers ----

  defp arm_debounce(gate, target_seq, owner_pid, addressed? \\ false) do
    # A line calling the Worker by name keeps the batch addressed and fires it at once.
    addressed? = addressed? or match?(%{addressed: true}, gate.pending_debounce)
    gate = cancel_debounce(gate)
    now = monotonic_ms()

    first_at =
      case gate.pending_debounce do
        %{first_at: t} -> t
        _ -> now
      end

    delay =
      if addressed?, do: 1, else: max(min(now + debounce_ms(), first_at + max_wait_ms()) - now, 1)

    token = gate.next_token

    timer_ref =
      SystemsClock.send_after(owner_pid, {:collaboration_wake_gate_debounce, token}, delay)

    %{
      gate
      | pending_debounce: %{
          token: token,
          timer_ref: timer_ref,
          first_at: first_at,
          target_seq: target_seq,
          addressed: addressed?
        },
        next_token: token + 1
    }
  end

  defp clear_transient(gate) do
    %{
      gate
      | pending_debounce: nil,
        inflight_token: nil,
        inflight_worker_busy?: false,
        inflight_target_seq: nil
    }
  end

  defp cancel_debounce(%__MODULE__{pending_debounce: %{timer_ref: ref}} = gate) do
    _ = SystemsClock.cancel_timer(ref)
    gate
  end

  defp cancel_debounce(gate), do: gate

  defp superseded_after?(messages, target_seq, conversation, worker_busy?) do
    Enum.any?(messages, fn m ->
      seq = m["seq"]

      is_integer(seq) and seq > target_seq and
        ((not worker_busy? and worker_authored?(conversation, m)) or
           (user_authored?(m) and get_in(m, ["metadata", "context_only"]) != true) or
           get_in(m, ["metadata", "event_type"]) == @event_type)
    end)
  end

  @doc false
  @spec candidate_message_ids([map()], non_neg_integer(), pos_integer()) :: [String.t()]
  def candidate_message_ids(messages, split_seq, target_seq) do
    messages
    |> Enum.filter(fn m ->
      seq = m["seq"]

      m["kind"] == "message" and is_integer(seq) and seq > split_seq and seq <= target_seq and
        user_authored?(m) and get_in(m, ["metadata", "context_only"]) == true and
        is_binary(m["message_id"])
    end)
    |> Enum.sort_by(& &1["seq"])
    |> Enum.map(& &1["message_id"])
  end

  defp build_participants(conversation, messages) do
    host_id =
      conversation["owner_user_id"] ||
        get_in(conversation, ["metadata", "collaboration", "host_user_id"])

    raw_users =
      messages
      |> Enum.filter(&user_authored?/1)
      |> Enum.map(fn m ->
        uid = m["user_id"] || m["participant_id"] || "unknown"
        name = participant_display_name(m)
        role = participant_role(uid, host_id, m)
        {uid, role, name}
      end)
      |> Enum.uniq_by(&elem(&1, 0))

    {participants, id_map} =
      raw_users
      |> Enum.with_index(1)
      |> Enum.reduce({[], %{}}, fn {{uid, role, name}, idx}, {list, map} ->
        opaque = "p#{idx}"
        entry = %{"id" => opaque, "role" => role, "name" => slice_text(name, @max_name_chars)}
        {[entry | list], Map.put(map, uid, opaque)}
      end)

    {Enum.reverse(participants), id_map}
  end

  defp participant_role(uid, host_id, _msg) when is_binary(host_id) and uid == host_id, do: "host"

  defp participant_role(_uid, _host_id, msg) do
    if get_in(msg, ["metadata", "guest"]) == true or msg["actor_type"] == "provider_user",
      do: "guest",
      else: "member"
  end

  defp participant_display_name(msg) do
    Enum.find_value(
      [
        get_in(msg, ["metadata", "sender_name"]),
        get_in(msg, ["metadata", "author_name"]),
        msg["sender_name"],
        msg["user_name"],
        msg["display_name"]
      ],
      "participant",
      fn
        value when is_binary(value) ->
          case String.trim(value) do
            "" -> nil
            trimmed -> trimmed
          end

        _ ->
          nil
      end
    )
  end

  defp sender_key(conversation, msg, id_map) do
    if worker_authored?(conversation, msg) do
      "assistant"
    else
      uid = msg["user_id"] || msg["participant_id"] || "unknown"
      Map.get(id_map, uid, "participant")
    end
  end

  defp format_context_message(conversation, msg, id_map, now_ms) do
    entry = %{
      "from" => sender_key(conversation, msg, id_map),
      "age_s" => age_seconds(now_ms, msg["created_at"]),
      "text" => slice_text(ConversationMessage.visible_text(msg), @max_text_chars)
    }

    case extract_attachments(msg) do
      [] -> entry
      attachments -> Map.put(entry, "attachments", attachments)
    end
  end

  defp format_new_message(conversation, msg, id_map, msg_author_by_id, now_ms) do
    entry = %{
      "from" => sender_key(conversation, msg, id_map),
      "age_s" => age_seconds(now_ms, msg["created_at"]),
      "text" => slice_text(ConversationMessage.visible_text(msg), @max_text_chars),
      "attachments" => extract_attachments(msg)
    }

    case msg["reply_to_message_id"] do
      reply_id when is_binary(reply_id) ->
        case Map.get(msg_author_by_id, reply_id) do
          nil -> entry
          author -> Map.put(entry, "reply_to", author)
        end

      _ ->
        entry
    end
  end

  defp extract_attachments(%{"content" => blocks}) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"type" => type} = block when type in ["image", "file", "audio", "video", "document"] ->
        name = block["display_name"] || block["filename"] || block["name"] || ""
        [%{"type" => type, "name" => slice_text(name, 80)}]

      _ ->
        []
    end)
    |> Enum.take(@max_attachments)
  end

  defp extract_attachments(_msg), do: []

  defp worker_authored?(%{"task_worker_agent_id" => worker_id}, %{
         "actor_type" => "agent",
         "agent_id" => worker_id
       })
       when is_binary(worker_id) and worker_id != "",
       do: true

  defp worker_authored?(_conversation, _msg), do: false

  defp user_authored?(%{"actor_type" => actor_type}),
    do: actor_type in ["user", "provider_user"]

  defp user_authored?(_msg), do: false

  defp age_seconds(now_ms, created_at) when is_integer(now_ms) and is_integer(created_at),
    do: max(div(now_ms - created_at, 1_000), 0)

  defp age_seconds(_now_ms, _created_at), do: 0

  defp slice_text(nil, _max), do: ""

  defp slice_text(value, max) do
    value
    |> to_string()
    |> String.trim()
    |> String.slice(0, max)
  end

  defp tail_slice(text, max) when is_binary(text) do
    len = String.length(text)
    if len <= max, do: text, else: String.slice(text, len - max, max)
  end

  defp prune_window(timestamps, now) do
    cutoff = now - rate_window_ms()
    Enum.filter(timestamps, &(&1 >= cutoff))
  end

  defp monotonic_ms, do: SystemsClock.monotonic_time(:millisecond)

  defp debounce_ms,
    do:
      SystemsRuntime.get_env(
        :salix_im,
        :collaboration_wake_gate_debounce_ms,
        @default_debounce_ms
      )

  defp max_wait_ms,
    do:
      SystemsRuntime.get_env(
        :salix_im,
        :collaboration_wake_gate_max_wait_ms,
        @default_max_wait_ms
      )

  defp rate_window_ms,
    do:
      SystemsRuntime.get_env(
        :salix_im,
        :collaboration_wake_gate_rate_window_ms,
        @default_rate_window_ms
      )

  defp max_evals_per_window,
    do:
      SystemsRuntime.get_env(
        :salix_im,
        :collaboration_wake_gate_max_evals_per_window,
        @default_max_evals_per_window
      )

  defp max_wakes_per_window,
    do:
      SystemsRuntime.get_env(
        :salix_im,
        :collaboration_wake_gate_max_wakes_per_window,
        @default_max_wakes_per_window
      )
end
