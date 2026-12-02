defmodule SalixIM.TaskTitleRefinement do
  @moduledoc """
  Threshold-triggered dynamic Task title refinement.

  State lives in the server-owned top-level `"dynamic_title"` field on newly
  created `agent_task` conversation records (stripped from API payloads and
  unreachable by agent `metadata` updates). Pre-rollout Tasks without this field
  do not participate.

  Thresholds:
    * First refinement: >= 3 new visible messages and >= 120 chars since `last_seq`.
    * Subsequent refinements (up to 3 total): >= 6 new visible messages and >= 300 chars.
    * Placeholder title on first attempt: >= 1 visible message and >= 20 chars.
    * Total attempts (including `:keep` and errors) are capped at 6 per Task.

  Any non-refinement title update (human edit or explicit Router rename) sets
  `"locked" => true` inside `ConversationActor`. Background checks update only
  `last_seq` and `attempts` on the actor's current record and never modify
  `"locked"`.
  """

  require Logger

  alias SalixIM.{Conversations, ConversationServer}
  alias SalixStore.Ids

  @field "dynamic_title"

  @max_refinements 3
  @max_attempts 6
  @initial_min_messages 3
  @initial_min_chars 120
  @subsequent_min_messages 6
  @subsequent_min_chars 300
  @placeholder_min_messages 1
  @placeholder_min_chars 20
  @context_tail_messages 12
  @max_transcript_chars 2_400

  @open_statuses ["active", "in_progress", "ready_for_review", "in_review", "escalated"]
  @static_placeholders ["", "Chat", "Default", "Untitled", "Task for Worker"]

  @doc "Server-owned top-level field storing dynamic title state on Task records."
  @spec field() :: String.t()
  def field, do: @field

  @doc "Initial dynamic title state for a newly created `agent_task` conversation."
  @spec initial_state() :: map()
  def initial_state do
    %{
      "last_seq" => 1,
      "refinements" => 0,
      "attempts" => 0,
      "locked" => false
    }
  end

  @doc "Feature flag (`config :salix_im, :dynamic_task_titles`)."
  @spec enabled?() :: boolean()
  def enabled?, do: SystemsRuntime.get_env(:salix_im, :dynamic_task_titles, true) == true

  @doc "Configured `SalixIM.Ports.TaskTitleRefiner` implementation."
  @spec refiner() :: module() | nil
  def refiner, do: SystemsRuntime.get_env(:salix_im, :task_title_refiner)

  @doc "True when the conversation is enrolled and unlocked for dynamic title updates."
  @spec can_apply_refinement?(map()) :: boolean()
  def can_apply_refinement?(record) when is_map(record) do
    case current_state(record) do
      %{locked: false, refinements: refinements} when refinements < @max_refinements -> true
      _ -> false
    end
  end

  def can_apply_refinement?(_), do: false

  @doc "Locks dynamic title refinement on an enrolled Task record."
  @spec lock(map()) :: map()
  def lock(record) when is_map(record) do
    case record[@field] do
      state when is_map(state) ->
        Map.put(record, @field, Map.put(state, "locked", true))

      _ ->
        record
    end
  end

  @doc "Actor-owned update after a `:keep` or failed refinement check; never alters `locked`."
  @spec record_attempt(map(), non_neg_integer()) :: map()
  def record_attempt(record, last_seq) when is_map(record) and is_integer(last_seq) do
    case record[@field] do
      state when is_map(state) ->
        next = %{
          "last_seq" => max(parse_non_neg_int(state["last_seq"], 1), max(last_seq, 0)),
          "refinements" => parse_non_neg_int(state["refinements"], 0),
          "attempts" => parse_non_neg_int(state["attempts"], 0) + 1,
          "locked" => state["locked"] == true
        }

        Map.put(record, @field, next)

      _ ->
        record
    end
  end

  @doc "Actor-owned update after applying a refined title; never alters `locked`."
  @spec record_refinement(map(), non_neg_integer()) :: map()
  def record_refinement(record, last_seq) when is_map(record) and is_integer(last_seq) do
    case record[@field] do
      state when is_map(state) ->
        next = %{
          "last_seq" => max(parse_non_neg_int(state["last_seq"], 1), max(last_seq, 0)),
          "refinements" => parse_non_neg_int(state["refinements"], 0) + 1,
          "attempts" => parse_non_neg_int(state["attempts"], 0) + 1,
          "locked" => state["locked"] == true
        }

        Map.put(record, @field, next)

      _ ->
        record
    end
  end

  @doc "Returns normalized dynamic title state, or `nil` if the Task is not enrolled."
  @spec current_state(map()) ::
          %{
            last_seq: non_neg_integer(),
            refinements: non_neg_integer(),
            attempts: non_neg_integer(),
            locked: boolean()
          }
          | nil
  def current_state(record) when is_map(record) do
    case record[@field] || Map.get(record, :dynamic_title) do
      state when is_map(state) ->
        %{
          last_seq: parse_non_neg_int(state["last_seq"] || state[:last_seq], 1),
          refinements: parse_non_neg_int(state["refinements"] || state[:refinements], 0),
          attempts: parse_non_neg_int(state["attempts"] || state[:attempts], 0),
          locked: (state["locked"] || state[:locked]) == true
        }

      _ ->
        nil
    end
  end

  def current_state(_), do: nil

  @doc "True when `title` is an auto-placeholder (blank, generic, or `Task for <worker>`)."
  @spec placeholder_title?(term(), String.t() | nil) :: boolean()
  def placeholder_title?(title, worker_name \\ nil) do
    trimmed = title |> to_string() |> String.trim()

    trimmed in @static_placeholders or
      (is_binary(worker_name) and String.trim(worker_name) != "" and
         trimmed == "Task for " <> String.trim(worker_name))
  end

  @doc """
  Pure threshold decision on a Task conversation context and its recent messages.

  Returns `{:refine, context}` when enough new visible content has accumulated,
  otherwise `:skip`.
  """
  @spec threshold_decision(map(), [map()], keyword()) :: {:refine, map()} | :skip
  def threshold_decision(conversation, messages, opts \\ [])

  def threshold_decision(conversation, messages, opts)
      when is_map(conversation) and is_list(messages) do
    kind = field_val(conversation, "kind", :kind)
    status = field_val(conversation, "status", :status)
    title = (field_val(conversation, "title", :title) || "") |> to_string() |> String.trim()
    worker_name = Keyword.get(opts, :worker_name) || field_val(conversation, "worker_name", :worker_name)
    state = current_state(conversation)

    cond do
      kind != "agent_task" ->
        :skip

      status not in @open_statuses ->
        :skip

      is_nil(state) ->
        :skip

      state.locked ->
        :skip

      state.refinements >= @max_refinements ->
        :skip

      state.attempts >= @max_attempts ->
        :skip

      true ->
        visible = Enum.filter(messages, &visible_message?/1)

        {min_msgs, min_chars, base_seq} =
          cond do
            state.attempts == 0 and placeholder_title?(title, worker_name) ->
              {@placeholder_min_messages, @placeholder_min_chars, 0}

            state.refinements == 0 ->
              {@initial_min_messages, @initial_min_chars, state.last_seq}

            true ->
              {@subsequent_min_messages, @subsequent_min_chars, state.last_seq}
          end

        new_visible = Enum.filter(visible, &(message_seq(&1) > base_seq))
        new_count = length(new_visible)
        new_chars = Enum.reduce(new_visible, 0, fn msg, acc -> acc + visible_text_length(msg) end)
        max_seq = Enum.reduce(visible, state.last_seq, fn msg, acc -> max(acc, message_seq(msg)) end)

        if new_count >= min_msgs and new_chars >= min_chars do
          {:refine,
           %{
             current_title: title,
             worker_name: worker_name,
             new_message_count: new_count,
             new_char_count: new_chars,
             last_seq: max_seq,
             refinements: state.refinements,
             attempts: state.attempts,
             transcript: build_transcript(visible)
           }}
        else
          :skip
        end
    end
  end

  def threshold_decision(_conversation, _messages, _opts), do: :skip

  @doc """
  Post-commit hook called by `ConversationActor` when a message is inserted.

  Performs an O(1) eligibility check and delegates async scheduling to the
  configured `TaskTitleRefiner` port (`SalixAgent.DependencyRunner` in prod).
  Never blocks and never raises.
  """
  @spec maybe_refine_async(String.t(), map(), map()) :: :ok
  def maybe_refine_async(group_id, conversation, message)
      when is_binary(group_id) and is_map(conversation) and is_map(message) do
    refiner_mod = refiner()

    if enabled?() and is_atom(refiner_mod) and not is_nil(refiner_mod) and
         eligible_precheck?(conversation, message) do
      conversation_id = conversation["conversation_id"]
      tenant_id = safe_tenant_id(group_id)

      if is_binary(conversation_id) and conversation_id != "" and is_binary(tenant_id) do
        _ =
          refiner_mod.schedule(tenant_id, conversation_id, fn ->
            _ = refine_now(group_id, conversation_id, refiner: refiner_mod)
            :ok
          end)
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def maybe_refine_async(_group_id, _conversation, _message), do: :ok

  @doc """
  Synchronously evaluates thresholds and runs one refinement pass if due.
  """
  @spec refine_now(String.t(), String.t(), keyword()) ::
          {:ok, :skipped | :kept | {:updated, String.t()}} | {:error, term()}
  def refine_now(group_id, conversation_id, opts \\ [])
      when is_binary(group_id) and is_binary(conversation_id) do
    refiner_mod = Keyword.get(opts, :refiner, refiner())

    with true <- is_atom(refiner_mod) and not is_nil(refiner_mod),
         {:ok, ctx} <- ConversationServer.get_dynamic_title_context(group_id, conversation_id),
         {:ok, %{"messages" => messages}} <-
           Conversations.list_group_conversation_message_page(group_id, conversation_id,
             limit: @context_tail_messages
           ),
         {:refine, decision} <- threshold_decision(ctx, messages),
         {:ok, identity} <- build_identity(group_id, conversation_id, ctx) do
      request = %{
        current_title: decision.current_title,
        transcript: decision.transcript,
        refinements: decision.refinements
      }

      case refiner_mod.refine(request, identity) do
        {:ok, {:update, raw_title}} ->
          apply_refined_title(group_id, conversation_id, decision, raw_title)

        {:ok, :keep} ->
          _ = ConversationServer.record_dynamic_title_attempt(group_id, conversation_id, decision.last_seq)
          {:ok, :kept}

        {:error, reason} ->
          Logger.debug(
            "dynamic task title refinement skipped on error conversation=#{conversation_id}: #{inspect(reason)}"
          )

          _ = ConversationServer.record_dynamic_title_attempt(group_id, conversation_id, decision.last_seq)
          {:error, reason}
      end
    else
      false -> {:ok, :skipped}
      :skip -> {:ok, :skipped}
      {:error, :no_agent} -> {:ok, :skipped}
      {:error, reason} -> {:error, reason}
    end
  end

  defp apply_refined_title(group_id, conversation_id, decision, raw_title) do
    title = raw_title |> to_string() |> String.trim()

    cond do
      title == "" or placeholder_title?(title, decision.worker_name) or
          title == decision.current_title ->
        _ = ConversationServer.record_dynamic_title_attempt(group_id, conversation_id, decision.last_seq)
        {:ok, :kept}

      true ->
        attrs = %{
          "title" => title,
          if_title: decision.current_title,
          dynamic_title_refinement: true,
          dynamic_title_last_seq: decision.last_seq
        }

        case ConversationServer.update_group_conversation(group_id, conversation_id, attrs) do
          {:ok, _updated} ->
            {:ok, {:updated, title}}

          {:error, {:conflict, _}} ->
            {:ok, :skipped}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp eligible_precheck?(conversation, message) do
    case current_state(conversation) do
      %{locked: false, refinements: refinements, attempts: attempts, last_seq: last_seq}
      when refinements < @max_refinements and attempts < @max_attempts ->
        min_gap =
          cond do
            attempts == 0 and placeholder_title?(conversation["title"]) -> 0
            refinements == 0 -> @initial_min_messages
            true -> @subsequent_min_messages
          end

        seq = message_seq(message)
        seq_ready? = seq == 0 or seq - last_seq >= min_gap

        conversation["kind"] == "agent_task" and
          conversation["status"] in @open_statuses and
          visible_message?(message) and
          seq_ready?

      _ ->
        false
    end
  end

  defp build_identity(group_id, conversation_id, ctx) do
    agent_id = ctx[:agent_id]
    tenant_id = ctx[:tenant_id] || safe_tenant_id(group_id)

    if is_binary(agent_id) and agent_id != "" and is_binary(tenant_id) and tenant_id != "" do
      {:ok, %{tenant_id: tenant_id, agent_id: agent_id, conversation_id: conversation_id}}
    else
      {:error, :no_agent}
    end
  end

  defp safe_tenant_id(group_id) do
    Ids.tenant_id_from_group!(group_id)
  rescue
    _ -> nil
  end

  defp visible_message?(msg) when is_map(msg) do
    actor_type = msg["actor_type"] || msg[:actor_type]
    kind = msg["kind"] || msg[:kind] || "message"

    actor_type in ["user", "agent"] and
      kind not in ["system", "status", "activity", "internal"] and
      visible_text_length(msg) > 0
  end

  defp visible_message?(_), do: false

  defp message_seq(msg) when is_map(msg) do
    parse_non_neg_int(msg["seq"] || msg[:seq], 0)
  end

  defp visible_text_length(msg) do
    msg
    |> extract_message_text()
    |> String.length()
  end

  defp extract_message_text(msg) when is_map(msg) do
    case msg["content"] || msg[:content] do
      text when is_binary(text) ->
        String.trim(text)

      blocks when is_list(blocks) ->
        blocks
        |> Enum.map(fn
          %{"type" => "text", "text" => text} when is_binary(text) -> String.trim(text)
          %{"text" => text} when is_binary(text) -> String.trim(text)
          %{text: text} when is_binary(text) -> String.trim(text)
          _ -> ""
        end)
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n")

      _ ->
        ""
    end
  end

  defp extract_message_text(_), do: ""

  defp build_transcript(messages) do
    messages
    |> Enum.take(-@context_tail_messages)
    |> Enum.map(fn msg ->
      role = if (msg["actor_type"] || msg[:actor_type]) == "user", do: "User", else: "Assistant"
      text = msg |> extract_message_text() |> String.slice(0, 400)
      "#{role}: #{text}"
    end)
    |> Enum.join("\n")
    |> String.slice(0, @max_transcript_chars)
  end

  defp field_val(map, str_key, atom_key) do
    case Map.fetch(map, str_key) do
      {:ok, value} -> value
      :error -> Map.get(map, atom_key)
    end
  end

  defp parse_non_neg_int(val, _default) when is_integer(val) and val >= 0, do: val
  defp parse_non_neg_int(_, default), do: default
end
