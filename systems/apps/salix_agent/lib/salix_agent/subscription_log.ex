defmodule SalixAgent.SubscriptionLog do
  @moduledoc false
  require Logger

  @ids ~w(tenant_id agent_id session_id account_id worker_request_id)a
  @numbers ~w(timeout_ms candidate_count ready_count cooling_count retry_after_ms duration_ms host_frames host_bytes host_first_frame_ms active_calls http_status)a
  @codes ~w(not_found conflict unavailable not_configured authorization_unavailable invalid_input request_too_large worker_busy worker_unavailable worker_down worker_timeout worker_first_event_timeout worker_idle_timeout worker_cancelled worker_operation_failed model_required invalid_provider provider_mismatch invalid_request invalid_credential prepare_failed quota_unavailable reset_unavailable reset_pending reset_in_progress exchange_failed subscription_request_failed upstream_stream_failed context_length_exceeded account_proxy_timeout response_too_large invalid_protocol caller_cancelled exception storage_error provider_error unknown)
  # Mirrors sdkFailureClass in systems/account-proxy/observation.go;
  # TestHostKnowsEveryFailureClass there checks the two lists agree.
  @failure_classes ~w(stream_missing_terminal empty_incomplete_response model_not_found invalid_value cyber_policy server_error rate_limit_exceeded rate_limit_error usage_limit_reached auth_unavailable authentication_error invalid_request_error context_too_large context_length_exceeded thinking_signature_invalid previous_response_not_found service_unavailable_error server_is_overloaded overloaded_error api_error request_too_large not_found_error permission_error billing_error timeout_error stream_missing_message_stop unclassified)
  @operations ~w(/normalize /prepare /quota /quota/reset /oauth/begin /oauth/device/begin /oauth/device/poll /oauth/exchange /v1/responses /v1/responses/compact /v1/messages /v1/chat/completions /v1/images/generations /v1/images/edits)

  def emit(event, fields \\ []) do
    fields = sanitize(fields)
    level = if fields[:outcome] in ["error", "exception"], do: :warning, else: :info
    Logger.log(level, event, fields)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def context(fields, fun) do
    previous = Logger.metadata()
    Logger.metadata(sanitize(fields))

    try do
      fun.()
    after
      Logger.reset_metadata(previous)
    end
  end

  def span(event, fields, fun, extra \\ fn -> [] end) do
    started = SystemsClock.monotonic_time(:millisecond)
    emit(event <> "_start", fields)

    try do
      result = if is_function(fun, 1), do: fun.(started), else: fun.()
      finish(event, fields, result_fields(result), started, extra)
      result
    catch
      kind, reason ->
        finish(event, fields, [outcome: "exception", error_code: "exception"], started, extra)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp finish(event, fields, result, started, extra) do
    emit(
      event <> "_finish",
      fields ++
        result ++
        [duration_ms: max(SystemsClock.monotonic_time(:millisecond) - started, 0)] ++ extra.()
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def result_fields({:error, status, code, _, failure_class}),
    do: [outcome: "error", http_status: status, error_code: code, failure_class: failure_class]

  def result_fields({:error, {:worker_rejected, status, code}}),
    do: [outcome: "error", http_status: status, error_code: code]

  def result_fields({:error, reason}) when is_atom(reason),
    do: [outcome: "error", error_code: Atom.to_string(reason)]

  def result_fields({:error, %{} = reason}),
    do: [
      outcome: "error",
      error_code: "provider_error",
      http_status: Map.get(reason, "status"),
      retry_after_ms: Map.get(reason, "retry_after_ms")
    ]

  def result_fields({:error, _}), do: [outcome: "error", error_code: "unknown"]
  def result_fields(_), do: [outcome: "ok"]

  @doc "The worker's failure class, or nil. A value outside the closed set is `unclassified`."
  def failure_class(nil), do: nil
  def failure_class(value) when value in @failure_classes, do: value
  def failure_class(_), do: "unclassified"

  def frame(stats, bytes, started) do
    if SystemsRuntime.Atomics.add_get(stats, 1, 1) == 1 do
      SystemsRuntime.Atomics.put(
        stats,
        3,
        max(SystemsClock.monotonic_time(:millisecond) - started, 0) + 1
      )
    end

    SystemsRuntime.Atomics.add(stats, 2, byte_size(bytes))
    :ok
  rescue
    _ -> :ok
  end

  def stats(stats) do
    [
      host_frames: SystemsRuntime.Atomics.get(stats, 1),
      host_bytes: SystemsRuntime.Atomics.get(stats, 2),
      host_first_frame_ms:
        if(SystemsRuntime.Atomics.get(stats, 3) > 0, do: SystemsRuntime.Atomics.get(stats, 3) - 1)
    ]
  end

  def sanitize(fields) do
    Enum.flat_map(fields, fn
      {key, value} when key in @ids and is_binary(value) ->
        if byte_size(value) <= 256 and Regex.match?(~r/\A[A-Za-z0-9_:-]+\z/, value),
          do: [{key, value}],
          else: []

      {key, value} when key in @numbers and is_integer(value) and value >= 0 ->
        [{key, value}]

      {:provider, value} ->
        if SalixAgent.AccountPool.provider?(value), do: [provider: value], else: []

      {:stream, value} when is_boolean(value) ->
        [stream: value]

      {:operation, value} when value in @operations ->
        [operation: value]

      {:outcome, value} when value in ["ok", "error", "exception", "cancelled"] ->
        [outcome: value]

      {:error_code, value} when value in @codes ->
        [error_code: value]

      {:error_code, _} ->
        [error_code: "unknown"]

      {:failure_class, value} when value in @failure_classes ->
        [failure_class: value]

      _ ->
        []
    end)
  rescue
    _ -> []
  end
end
