defmodule SalixStore.AgentVMMGatewayControl do
  @moduledoc """
  The control decisions Salix makes for an Agent VMM gateway: authenticate a
  Host credential, settle its hello and observations, hand out and commit
  commands, and observe sessions.

  `call/3` takes the gateway instance that asks, one operation and its JSON
  body, and answers `{status, body}`: an HTTP-style status and a JSON-encodable
  map, or `nil` for no content. The node's own worker
  (`SalixStore.AgentVMM.Worker`) and the gateway control HTTP routes
  (`SalixWeb.Router`, `/v1/compute/*`) both answer from here, so one gateway
  sees one contract over either path.

  This module owns no state. Durable facts stay with `SalixStore.AgentVMM`.
  """

  alias SalixStore.AgentVMM

  @operations %{
    "authenticate" => :authenticate,
    "observe_hello" => :observe_hello,
    "settle_observation" => :settle_observation,
    "claim_command" => :claim_command,
    "commit_result" => :commit_result,
    "disconnected" => :disconnected,
    "observe_session" => :observe_session
  }

  @type operation ::
          :authenticate
          | :observe_hello
          | :settle_observation
          | :claim_command
          | :commit_result
          | :disconnected
          | :observe_session

  @doc "The operation a worker names, or `:error` for a name this Salix does not serve."
  @spec operation(term()) :: {:ok, operation()} | :error
  def operation(name), do: Map.fetch(@operations, name)

  @spec call(String.t(), operation(), map()) :: {pos_integer(), map() | nil}
  def call(gateway_instance_id, operation, body)
      when is_binary(gateway_instance_id) and is_atom(operation) and is_map(body) do
    dispatch(operation, gateway_instance_id, body)
  end

  defp dispatch(:authenticate, _gateway, body) do
    with registration_id when is_binary(registration_id) <- body["registration_id"],
         {:ok, credential} <- Base.decode64(body["credential_b64"] || ""),
         :ok <- AgentVMM.authenticate_registration(registration_id, credential) do
      {200, nil}
    else
      {:error, :unavailable} -> {503, %{error: "registration_authentication_unavailable"}}
      _ -> {401, %{error: "registration_credential_rejected"}}
    end
  end

  defp dispatch(:observe_hello, gateway, body) do
    with {:ok, hello} <- decode_b64_json(body["hello_b64"]),
         registration_id when is_binary(registration_id) <- hello["registrationId"],
         {:ok, epoch} <- uint64_decimal_value(hello["connectionEpoch"]),
         {:ok, :ok} <-
           AgentVMM.observe_registration(
             registration_id,
             gateway,
             Map.put(hello, "connectionEpoch", epoch)
           ) do
      {200, nil}
    else
      {:error, :stale_connection} -> {409, %{error: "stale_connection"}}
      other -> connection_observation_error(other)
    end
  end

  defp dispatch(:settle_observation, gateway, body) do
    with registration_id when is_binary(registration_id) <- body["registration_id"],
         {:ok, renewal} <- decode_b64_json(body["renewal_b64"]),
         {:ok, epoch} <- uint64_decimal_value(renewal["connectionEpoch"]),
         observation when is_map(observation) <- renewal["observation"],
         {:ok, :ok} <-
           AgentVMM.settle_registration_observation(registration_id, gateway, epoch, observation) do
      {200, nil}
    else
      {:error, reason} when reason in [:stale_connection, :stale_observation] ->
        {409, %{error: "stale_observation"}}

      other ->
        connection_observation_error(other)
    end
  end

  defp dispatch(:claim_command, gateway, body) do
    with {:ok, epoch} <- uint64_decimal_value(body["connection_epoch"]) do
      case AgentVMM.claim_registration_command(body["registration_id"], gateway, epoch) do
        {:ok, nil} ->
          {204, nil}

        {:ok, %{payload: %{"command_json" => command}}} when is_map(command) ->
          {200, %{command_json: command}}

        {:ok, _} ->
          {500, %{error: "invalid_command_projection"}}

        {:error, :stale_connection} ->
          {409, %{error: "stale_connection"}}

        {:error, :unauthorized} ->
          {403, %{error: "registration_inactive"}}

        _ ->
          {503, %{error: "control_unavailable"}}
      end
    else
      _ -> {422, %{error: "invalid_connection_epoch"}}
    end
  end

  defp dispatch(:commit_result, gateway, body) do
    transcript = body["transcript"] || %{}
    result = transcript["result"] || %{}
    ack = transcript["ack"] || %{}
    evidence = transcript["evidence"] || %{}
    command_id = result["commandId"] || ack["commandId"] || evidence["commandId"]

    epoch_value =
      result["connectionEpoch"] || ack["connectionEpoch"] || evidence["connectionEpoch"]

    status =
      case result["outcome"] do
        "COMMAND_OUTCOME_SUCCEEDED" -> "succeeded"
        "COMMAND_OUTCOME_UNKNOWN" -> "unknown_outcome"
        nil -> "unknown_outcome"
        _ -> "failed"
      end

    with {:ok, epoch} <- uint64_decimal_value(epoch_value) do
      case AgentVMM.commit_registration_result(
             body["registration_id"],
             gateway,
             epoch,
             command_id,
             status,
             transcript
           ) do
        :ok -> {200, nil}
        {:error, :stale_command} -> {409, %{error: "stale_command"}}
        _ -> {503, %{error: "control_unavailable"}}
      end
    else
      _ -> {422, %{error: "invalid_connection_epoch"}}
    end
  end

  defp dispatch(:disconnected, gateway, body) do
    with {:ok, epoch} <- uint64_decimal_value(body["connection_epoch"]) do
      case AgentVMM.mark_connection_lost(body["registration_id"], gateway, epoch) do
        {:ok, _} -> {200, nil}
        _ -> {503, %{error: "control_unavailable"}}
      end
    else
      _ -> {422, %{error: "invalid_connection_epoch"}}
    end
  end

  defp dispatch(:observe_session, gateway, body) do
    with {:ok, header} <- decode_b64_json(body["header_b64"]),
         registration_id when is_binary(registration_id) <- header["registrationId"],
         {:ok, epoch} <- uint64_decimal_value(header["connectionEpoch"]),
         {:ok, :ok} <-
           AgentVMM.observe_session(
             registration_id,
             gateway,
             Map.put(header, "connectionEpoch", epoch)
           ) do
      session_ready(header["allocationId"])
      {200, nil}
    else
      _ -> {409, %{error: "stale_session"}}
    end
  end

  # Wakes the exact Workload once its Host session is committed. The reconciler
  # belongs to an app above this one, which names it in the configuration; its
  # sweep covers a lost wake.
  defp session_ready(allocation_id) when is_binary(allocation_id) do
    notifier = SystemsRuntime.get_env(:salix_store, :agent_vmm_session_notifier)

    if is_atom(notifier) and not is_nil(notifier) and SystemsRuntime.Proc.ensure_loaded?(notifier) and
         function_exported?(notifier, :host_session_ready, 1),
       do: notifier.host_session_ready(allocation_id)

    :ok
  end

  defp session_ready(_allocation_id), do: :ok

  # Hello and observation errors keep their category. Only an unparseable
  # payload is `invalid_observation`; inactive authority and an unavailable
  # store are distinct so the Host side can map them.
  defp connection_observation_error({:error, :authorization_expired}),
    do: {403, %{error: "authorization_expired"}}

  defp connection_observation_error({:error, :registration_inactive}),
    do: {403, %{error: "registration_inactive"}}

  defp connection_observation_error({:error, :unavailable}),
    do: {503, %{error: "control_unavailable"}}

  defp connection_observation_error(_other), do: {422, %{error: "invalid_observation"}}

  defp decode_b64_json(value) when is_binary(value) do
    with {:ok, raw} <- Base.decode64(value),
         {:ok, decoded} when is_map(decoded) <- Jason.decode(raw) do
      {:ok, decoded}
    else
      _ -> {:error, :invalid_encoding}
    end
  end

  defp decode_b64_json(_), do: {:error, :invalid_encoding}

  defp uint64_decimal_value(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed in 1..18_446_744_073_709_551_615 ->
        if Integer.to_string(parsed) == value,
          do: {:ok, value},
          else: {:error, :invalid_uint64}

      _ ->
        {:error, :invalid_uint64}
    end
  end

  defp uint64_decimal_value(_), do: {:error, :invalid_uint64}
end
