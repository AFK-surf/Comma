defmodule SalixVerifiedKernel.Session.Query.Runtime do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Activity, Data, Effect}
  alias SalixVerifiedKernel.Session.Query.State, as: StateQuery

  defp session_value(state, name),
    do: Data.default(Data.get_in_map(state, name), Data.get_atom_key(state, name))

  defp msg_value(message, name),
    do: Data.default(Data.get_atom_key(message, name), Data.get_in_map(message, name))

  defp prefix_integer(value) when is_integer(value), do: value
  defp prefix_integer(value) when is_float(value), do: Data.integer_value(value)

  defp prefix_integer(raw) when is_binary(raw) do
    if String.valid?(raw) do
      case Integer.parse(raw) do
        {n, _rest} -> n
        :error -> 0
      end
    else
      0
    end
  end

  defp prefix_integer(_), do: 0

  defp string_or_empty(nil), do: ""
  defp string_or_empty(value), do: Data.string_chars!(value)

  defp join_text(separator, parts) do
    parts
    |> Enum.map(fn
      raw when is_binary(raw) -> raw
      _ -> ""
    end)
    |> Enum.join(separator)
  end

  def session_json(state, agent_id) do
    last_id =
      Data.maximum(Data.sub(Data.default(Data.field(state, :next_message_id), 1), 1), 0)

    created = Data.default(Data.field(state, :created_at), 0)

    entries = [
      {"session_id", Data.field(state, :session_id)},
      {"agent_id", agent_id},
      {"runtime_kind", "internal"},
      {"name", Data.default(Data.field(state, :name), "Untitled")},
      {"hidden", Data.field(state, :hidden) === true},
      {"status", Data.string_chars!(Data.field(state, :status))},
      {"activity_status", Data.string_chars!(Activity.activity(state))},
      {"activity_status_updated_at", Data.field(state, :activity_status_updated_at)},
      {"activity_revision",
       Data.default(Data.field(state, :activity_revision), Data.field(state, :storage_revision))},
      {"created_at", created},
      {"last_activity_at", Data.default(Data.field(state, :last_activity_at), created)},
      {"message_count", StateQuery.total_message_count(state)},
      {"archived_through", Data.default(Data.field(state, :archived_through), 0)},
      {"last_ack_message_id", Data.field(state, :last_ack_message_id)},
      {"last_message_id", last_id},
      {"compacted_through", Data.default(Data.field(state, :compacted_through), 0)},
      {"summary_sequence", Data.default(Data.field(state, :summary_sequence), 0)},
      {"fork_request_id", Data.field(state, :fork_request_id)},
      {"issue", StateQuery.activity_issue(state)},
      {"source_agent_id", Data.field(state, :source_agent_id)},
      {"source_session_id", Data.field(state, :source_session_id)},
      {"source_schedule_id", Data.field(state, :source_schedule_id)},
      {"conversation_sources", Data.field(state, :conversation_sources)},
      {"compaction_failure", Data.field(state, :compaction_failure)},
      {"model", Data.get_in_map(state, :model)}
    ]

    entries |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()
  end

  def compact_result_for(state, source_id) do
    results = Data.default(Data.field(state, :compact_results), %{})
    if not is_map(results), do: Effect.fail(:badmap, [results])
    direct = Data.get_in_map(results, source_id)

    if Data.truthy?(direct) do
      direct
    else
      Data.enum_find(Data.default(Data.field(state, :events), []), fn fact ->
        msg_value(fact, "kind") === "session_compact_result" and
          msg_value(fact, "source_message_id") == source_id
      end)
    end
  end

  def lineage_source_session_id(state) do
    source = Data.field(state, :source_agent_id)

    if is_nil(source) or source === "" or source == Data.field(state, :agent_id) do
      Data.field(state, :source_session_id)
    else
      nil
    end
  end

  defp message_role(message),
    do: Data.string_chars!(Data.default(Data.aliases(message, [:role, "role"]), ""))

  def title_has_assistant?(state) do
    StateQuery.enum_any(Data.field(state, :messages), fn message ->
      message_role(message) === "assistant"
    end)
  end

  def normalize_content(raw) when is_binary(raw), do: Data.trim(raw)

  def normalize_content(blocks) when is_list(blocks) do
    parts =
      blocks
      |> Enum.map(fn block ->
        cond do
          is_map(block) and Data.get_in_map(block, "type") === "text" and
              Map.has_key?(block, "text") ->
            Data.string_chars!(Map.get(block, "text"))

          is_map(block) and Data.get_in_map(block, :type) === "text" and
              Map.has_key?(block, :text) ->
            Data.string_chars!(Map.get(block, :text))

          is_binary(block) ->
            block

          true ->
            ""
        end
      end)
      |> Enum.reject(&(&1 === ""))

    Data.trim(join_text("\n", parts))
  end

  def normalize_content(_), do: ""

  def title_source_content(state) do
    found =
      Data.enum_find(Data.field(state, :messages), fn message ->
        message_role(message) === "user"
      end)

    if is_nil(found) do
      ""
    else
      normalize_content(Data.aliases(found, [:content, "content"]))
    end
  end

  defp recovery_value(value, name) do
    found = Data.get_in_map(value, name)
    if is_nil(found), do: Data.get_atom_key(value, name), else: found
  end

  def latest_compaction_recovery(state) do
    direct = Data.get_in_map(state, :last_compaction_recovery)

    recovery =
      if Data.truthy?(direct) do
        direct
      else
        events = state |> Data.field(:events) |> Data.wrap() |> Enum.reverse()

        Data.enum_find(events, fn fact ->
          recovery_value(fact, "kind") === "compaction_recovery"
        end)
      end

    if is_map(recovery) do
      recovery
    else
      failure = Data.field(state, :compaction_failure)

      if is_map(failure) and Data.access!(failure, "recovery_summary_written") === true do
        created_at = Data.alias_val(failure, "created_at", "failed_at")

        Data.merge(failure, %{
          "kind" => "compaction_recovery",
          "compacted_through" => Data.field(state, :compacted_through),
          "summary_sequence" => Data.field(state, :summary_sequence),
          "created_at" => created_at
        })
      else
        nil
      end
    end
  end

  defp usage_tokens(message, first, second),
    do: prefix_integer(Data.default(msg_value(message, first), msg_value(message, second)))

  defp cache_read_tokens(message) do
    flat = msg_value(message, "cache_read_input_tokens")

    if Data.truthy?(flat) do
      prefix_integer(flat)
    else
      details = Data.access!(Data.default(message, %{}), "prompt_tokens_details")
      prefix_integer(Data.access!(details, "cached_tokens"))
    end
  end

  def billing_entries(state, {model, provider_type}) do
    session_id = session_value(state, "session_id")
    messages = Data.wrap(session_value(state, "messages"))

    Enum.flat_map(messages, fn message ->
      input = usage_tokens(message, "prompt_tokens", "input_tokens")
      output = usage_tokens(message, "completion_tokens", "output_tokens")

      if msg_value(message, "role") !== "assistant" or input + output <= 0 do
        []
      else
        declared = prefix_integer(msg_value(message, "total_tokens"))
        total = if declared > 0, do: declared, else: input + output
        steps = length(Data.wrap(msg_value(message, "tool_calls")))

        [
          %{
            "session_id" => session_id,
            "message_id" => prefix_integer(msg_value(message, "id")),
            "step_count" => steps,
            "model" => string_or_empty(Data.default(msg_value(message, "model"), model)),
            "provider_type" => provider_type,
            "call_kind" => "agent",
            "input_tokens" => input,
            "output_tokens" => output,
            "total_tokens" => total,
            "cache_read_input_tokens" => cache_read_tokens(message),
            "cache_write_input_tokens" =>
              usage_tokens(message, "cache_write_input_tokens", "cache_creation_input_tokens"),
            "cost_micros" => 0,
            "created_at" => prefix_integer(msg_value(message, "created_at"))
          }
        ]
      end
    end)
  end

  def billing_entries(_state, _args), do: Effect.fail(:function_clause)

  def input_dedupe_member?(state, source_id),
    do: Data.set_member?(Data.field(state, :input_dedupe), source_id)

  def snapshot_id(state) do
    revision = Data.field(state, :storage_revision)

    if Data.truthy?(revision) do
      revision
    else
      seq = Data.string_chars!(Data.default(Data.field(state, :last_seq), 0))
      if not is_binary(seq), do: Effect.fail(:badarg)
      "seq:" <> seq
    end
  end

  def table do
    [
      {"session_json", &session_json/2},
      {"compact_result_for", &compact_result_for/2},
      {"lineage_source_session_id", fn state, _ -> lineage_source_session_id(state) end},
      {"title_has_assistant?", fn state, _ -> title_has_assistant?(state) end},
      {"title_source_content", fn state, _ -> title_source_content(state) end},
      {"latest_compaction_recovery", fn state, _ -> latest_compaction_recovery(state) end},
      {"internal_session_billing_entries", &billing_entries/2},
      {"input_dedupe_member?", &input_dedupe_member?/2},
      {"session_snapshot_id", fn state, _ -> snapshot_id(state) end}
    ]
  end
end
