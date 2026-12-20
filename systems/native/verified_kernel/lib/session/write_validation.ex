defmodule SalixVerifiedKernel.Session.WriteValidation do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, ProviderReplies, Replies}

  @standalone [
    "tool_disclosure_revision",
    "skill_projection_revision",
    "runtime_context_version",
    "migration_notice_version"
  ]

  defp missing_text?(raw) when is_binary(raw), do: Data.trim(raw) == ""
  defp missing_text?(nil), do: true
  defp missing_text?(_), do: false

  defp identities(values) do
    values
    |> Enum.reject(&missing_text?/1)
    |> Enum.uniq()
  end

  defp is_string?(value, set), do: value in set

  defp is_text?(value, set) do
    Enum.any?(set, fn name ->
      value === name or
        case Data.fetch_existing_atom(name) do
          {:ok, atom} -> value === atom
          :error -> false
        end
    end)
  end

  defp positive?(n) when is_integer(n), do: n > 0
  defp positive?(_), do: false

  defp present_valid_string?(raw) when is_binary(raw) do
    String.valid?(raw) and Data.trim(raw) != ""
  end

  defp present_valid_string?(_), do: false

  defp validate_queue_append(event) do
    if not Map.has_key?(event, "kind"), do: Effect.fail(:function_clause)
    kind = Map.get(event, "kind")

    if kind not in ["user_message", "runtime_message"] do
      {:error, {:invalid_queue_kind, kind}}
    else
      payload = Data.default(Map.get(event, "payload"), %{})
      if not is_map(payload), do: Effect.fail(:badarg)
      payload = Data.stringify(payload)

      base = [
        Map.get(event, "dedupe_key"),
        Map.get(event, "source_message_id"),
        Map.get(payload, "source_message_id")
      ]

      if kind == "user_message" do
        role = Data.default(Map.get(payload, "role"), "user")

        cond do
          identities(base) == [] ->
            {:error, :user_message_identity_required}

          role not in ["user", "summary"] ->
            {:error, :user_message_role_invalid}

          role == "summary" and Map.get(event, "wake") !== false ->
            {:error, :summary_message_must_be_no_wake}

          true ->
            :ok
        end
      else
        if identities(base ++ [Map.get(payload, "runtime_message_id")]) == [] do
          {:error, :runtime_message_identity_required}
        else
          :ok
        end
      end
    end
  end

  defp runtime_identity?(event) do
    identities([
      Map.get(event, "dedupe_key"),
      Map.get(event, "source_message_id"),
      Map.get(event, "runtime_message_id")
    ]) != []
  end

  defp seed_tool_call_id(entry) do
    entry
    |> Map.get("tool_call_id")
    |> Data.default(Data.default(Map.get(entry, "tool_use_id"), Map.get(entry, "call_id")))
  end

  defp seed_has_tool_calls?(entry) do
    case Map.get(entry, "tool_calls") do
      calls when is_list(calls) -> calls != []
      nil -> false
      _ -> true
    end
  end

  defp valid_seed_tool_calls?(nil), do: true

  defp valid_seed_tool_calls?(calls) when is_list(calls) do
    Enum.all?(calls, fn call ->
      is_map(call) and Map.has_key?(call, "id") and Map.has_key?(call, "name") and
        Map.has_key?(call, "args") and not missing_text?(Map.get(call, "id")) and
        not missing_text?(Map.get(call, "name")) and is_map(Map.get(call, "args"))
    end)
  end

  defp valid_seed_tool_calls?(_), do: false

  defp validate_seed_entry(entry) do
    if not is_map(entry) or not Map.has_key?(entry, "role") do
      {:error, :invalid_transcript_seed_entry}
    else
      role = Map.get(entry, "role")

      content =
        if role == "runtime",
          do: Data.default(Map.get(entry, "content"), Map.get(entry, "summary")),
          else: Map.get(entry, "content")

      content_missing =
        if role == "assistant",
          do: missing_text?(content) and not seed_has_tool_calls?(entry),
          else: missing_text?(content)

      cond do
        role not in ["user", "assistant", "runtime", "summary", "tool"] ->
          {:error, {:invalid_transcript_seed_role, role}}

        identities([
          Map.get(entry, "dedupe_key"),
          Map.get(entry, "source_message_id"),
          Map.get(entry, "runtime_message_id"),
          seed_tool_call_id(entry)
        ]) == [] ->
          {:error, :transcript_seed_stable_identity_required}

        role == "tool" and missing_text?(seed_tool_call_id(entry)) ->
          {:error, :transcript_seed_tool_call_id_required}

        content_missing ->
          {:error, :transcript_seed_content_required}

        role == "assistant" and not valid_seed_tool_calls?(Map.get(entry, "tool_calls")) ->
          {:error, :transcript_seed_invalid_tool_calls}

        role != "assistant" and seed_has_tool_calls?(entry) ->
          {:error, :transcript_seed_tool_calls_only_supported_on_assistant}

        true ->
          :ok
      end
    end
  end

  defp validate_seed(event) do
    case Map.get(event, "entries") do
      [] ->
        {:error, :transcript_seed_entries_required}

      entries when is_list(entries) ->
        Enum.reduce_while(entries, :ok, fn entry, :ok ->
          case validate_seed_entry(Data.stringify(entry)) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
        end)

      _ ->
        {:error, :transcript_seed_entries_required}
    end
  end

  defp validate_stored_result(event) do
    json = Map.get(event, "result_json")
    sha = Map.get(event, "result_sha256")

    cond do
      not Data.valid_id?(Map.get(event, "session_id"), "ses1") ->
        {:error, :invalid_session_id}

      not Data.valid_id?(Map.get(event, "result_ref"), "trf1") ->
        {:error, :invalid_tool_result_ref}

      not present_valid_string?(Map.get(event, "tool_call_id")) ->
        {:error, :invalid_tool_result_tool_call_id}

      not present_valid_string?(Map.get(event, "tool_name")) ->
        {:error, :invalid_tool_result_tool_name}

      not is_binary(json) or not String.valid?(json) ->
        {:error, :invalid_tool_result_json}

      Map.get(event, "result_bytes") !== byte_size(json) ->
        {:error, :invalid_tool_result_bytes}

      Map.get(event, "result_chars") !== String.length(json) ->
        {:error, :invalid_tool_result_chars}

      not (is_binary(sha) and byte_size(sha) == 64 and sha == Data.hex(Data.sha256(json))) ->
        {:error, :invalid_tool_result_sha256}

      not present_valid_string?(Map.get(event, "status")) ->
        {:error, :invalid_tool_result_status}

      not is_boolean(Map.get(event, "is_error")) ->
        {:error, :invalid_tool_result_error_flag}

      true ->
        case Map.get(event, "stored_at_ms") do
          n when is_integer(n) and n >= 0 -> :ok
          _ -> {:error, :invalid_tool_result_timestamp}
        end
    end
  end

  defp validate_wait(wait) when is_map(wait) do
    wait = Data.stringify(wait)

    if Map.has_key?(wait, "deadline_ms") and not positive?(Map.get(wait, "deadline_ms")) do
      {:error, :invalid_wait}
    else
      id = Map.get(wait, "wait_id")
      if is_binary(id) or is_nil(id), do: :ok, else: {:error, :invalid_wait}
    end
  end

  defp validate_wait(_), do: {:error, :invalid_wait}

  defp lower_hex?(<<>>), do: true

  defp lower_hex?(<<b, rest::binary>>)
       when (b >= ?0 and b <= ?9) or (b >= ?a and b <= ?f),
       do: lower_hex?(rest)

  defp lower_hex?(_), do: false

  def valid_obligation_key?(key) when is_binary(key) do
    byte_size(key) == 64 and lower_hex?(key)
  end

  def valid_obligation_key?(_), do: false

  def validate_event(raw) when not is_map(raw), do: {:error, :invalid_event}

  def validate_event(raw) do
    event = Data.shallow_stringify(raw)

    if not Map.has_key?(event, "type") do
      :ok
    else
      type = Map.get(event, "type")
      has = fn key -> Map.has_key?(event, key) end
      get = fn key -> Map.get(event, key) end

      cond do
        type == "queue_append" ->
          validate_queue_append(event)

        type == "queue_consume" ->
          if positive?(get.("queue_id")), do: :ok, else: {:error, :invalid_queue_consume}

        type == "runtime_message" and get.("from_queue") === true ->
          if runtime_identity?(event), do: :ok, else: {:error, :runtime_message_identity_required}

        type == "transcript_seed" ->
          validate_seed(event)

        type == "runtime_message" and get.("from_context_provider") === true ->
          cond do
            not runtime_identity?(event) ->
              {:error, :runtime_message_identity_required}

            get.("no_wake") !== true ->
              {:error, :context_provider_runtime_message_must_be_no_wake}

            true ->
              :ok
          end

        type == "runtime_message" ->
          {:error, :runtime_message_must_come_from_queue}

        type == "delivery" and get.("from_queue") === true ->
          :ok

        type == "provider_reply_obligation_resolved" ->
          named = valid_obligation_key?(get.("obligation_key"))
          answered = is_map(get.("egress"))

          handed =
            get.("handed_off") === true and
              (is_nil(get.("source_message_id")) or is_binary(get.("source_message_id")))

          if named or answered or handed do
            :ok
          else
            {:error, :invalid_provider_reply_obligation_resolution}
          end

        type == "provider_card_obligation_added" ->
          conversation = get.("conversation_id")

          valid =
            is_binary(conversation) and conversation != "" and byte_size(conversation) <= 128

          if valid and positive?(get.("limit")),
            do: :ok,
            else: {:error, :invalid_provider_card_obligation}

        type == "delivery" ->
          {:error, :delivery_must_come_from_queue}

        type == "status" and has.("status") ->
          if is_text?(get.("status"), ["idle", "active"]),
            do: :ok,
            else: {:error, {:invalid_internal_session_status, get.("status")}}

        type == "activity_status" and has.("activity_status") ->
          if is_text?(get.("activity_status"), ["thinking", "execution", "messaging"]),
            do: :ok,
            else: {:error, {:invalid_internal_session_activity_status, get.("activity_status")}}

        type == "wait_set" ->
          if has.("wait"), do: validate_wait(get.("wait")), else: {:error, :invalid_wait}

        type == "capability_request_sync" ->
          id = get.("tool_call_id")
          if is_binary(id) and id != "", do: :ok, else: {:error, :invalid_capability_request_sync}

        type == "session_event" and
            is_string?(get.("kind"), [
              "runtime_failure_reply_attempted",
              "runtime_failure_reply_settled"
            ]) ->
          detail = get.("event")
          id = if is_map(detail), do: Map.get(detail, "tool_call_id"), else: nil

          valid =
            is_map(detail) and Map.has_key?(detail, "kind") and
              Map.has_key?(detail, "tool_call_id") and
              (Map.get(detail, "kind") == "ledger" or
                 ProviderReplies.failure_provider?(Map.get(detail, "kind"))) and
              is_binary(id) and id != ""

          if valid, do: :ok, else: {:error, :invalid_runtime_failure_reply}

        type == "tool_result_stored" ->
          validate_stored_result(event)

        type == "visible_reply_repair" ->
          if has.("status") and
               is_string?(get.("status"), ["required", "completed", "exhausted", "aborted"]),
             do: :ok,
             else: {:error, :invalid_visible_reply_repair_status}

        type == "visible_reply_activation_started" and has.("scope") ->
          if Replies.valid_scope?(get.("scope")),
            do: :ok,
            else: {:error, :invalid_visible_reply_activation_scope}

        type == "visible_reply_activation_finished" and has.("response_identity") ->
          if Replies.valid_response_identity?(get.("response_identity")),
            do: :ok,
            else: {:error, :invalid_visible_reply_activation_identity}

        is_string?(type, [
          "visible_reply_activation_started",
          "visible_reply_activation_finished"
        ]) ->
          {:error, :invalid_visible_reply_activation_event}

        type == "visible_reply_intent" and has.("assistant_message_id") and has.("content") and
          has.("scope") and has.("idempotency_key") ->
          key = get.("idempotency_key")

          if positive?(get.("assistant_message_id")) and is_binary(get.("content")) and
               is_map(get.("scope")) and is_binary(key) and key != "" do
            :ok
          else
            {:error, :invalid_visible_reply_lifecycle_event}
          end

        is_string?(type, ["visible_reply_committed", "visible_reply_aborted"]) and
            has.("idempotency_key") ->
          key = get.("idempotency_key")

          if is_binary(key) and key != "" do
            :ok
          else
            {:error, :invalid_visible_reply_lifecycle_event}
          end

        is_string?(type, [
          "visible_reply_intent",
          "visible_reply_committed",
          "visible_reply_aborted"
        ]) ->
          {:error, :invalid_visible_reply_lifecycle_event}

        type == "redact" ->
          {:error, :redact_session_event_removed}

        type == "context_provider_state" ->
          {:error, :context_provider_state_event_removed}

        is_string?(type, @standalone) ->
          {:error, :standalone_context_provider_event_removed}

        true ->
          :ok
      end
    end
  end

  def validate_events(events) when is_list(events) do
    Enum.reduce_while(events, :ok, fn event, :ok ->
      case validate_event(event) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  def validate_events(_), do: {:error, :invalid_events}

  def table do
    [{"validate_events", fn _state, events -> validate_events(events) end}]
  end
end
