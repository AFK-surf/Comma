defmodule SalixVoice.Carrier.WebSocket do
  @moduledoc """
  `comma.voice.v1` WebSocket voice codec (docs/messaging-voice.md).

  Every text frame is a JSON object that names its message in `type`. Binary
  frames are raw audio in the agreed format, at most 16 KB each; paced silence
  frames are audio too. The first client frame must be `session.start`
  `{audio_format, client, display_name?, local_device_id?}`, where `client`
  names the client and version (for example `comma-voice/1.0.0`), or
  `session.resume {resume_token, audio_format, client, local_device_id?}` to
  take over a live call after a lost connection. `local_device_id` is the
  station device the desktop client runs on; it lets `call.file` show a
  local file there. `client.metrics {underruns, jitter_ms, buffer_ms, rtt_ms}` is
  optional playback telemetry; a malformed one is ignored. `error.code` is the
  integer close code that follows the error. Unknown fields and message types
  are ignored in both directions.

  | Close code | Reason atoms |
  | --- | --- |
  | 1000 | normal ends (`:completed`, `:caller_hangup`, `:agent_hangup`, `:max_duration`) |
  | 4400 | `:bad_frame`, `:too_fast` |
  | 4401 | `:revoked` |
  | 4408 | `:start_timeout`, `:idle_timeout`, `:pong_timeout` |
  | 4409 | `:busy` |
  | 4404 | `:resume_expired` |
  | 4410 | `:slow_reader` |
  | 4503 | `:draining`, `:model_error`, `:unavailable`, `:node_full`, `:disabled`, `:not_configured` |
  """

  @behaviour SalixVoice.Carrier

  @subprotocol "comma.voice.v1"
  @max_frame_bytes 16 * 1024
  @max_text_bytes 16 * 1024
  @max_command_bytes 4_096
  @max_active_app_bytes 128
  @max_task_id_bytes 256
  @device_id_regex ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @client_request_id_regex ~r/\A[A-Za-z0-9._:-]{1,64}\z/
  @formats %{"pcmu_8k" => :pcmu_8k, "pcm16_24k" => :pcm16_24k}
  @modes %{"cua" => :cua, "voice" => :voice}
  @metrics [
    {"underruns", :underruns},
    {"jitter_ms", :jitter_ms},
    {"buffer_ms", :buffer_ms},
    {"rtt_ms", :rtt_ms}
  ]

  @doc "The WebSocket subprotocol this codec speaks."
  def subprotocol, do: @subprotocol

  @doc "Largest binary audio frame in either direction."
  def max_frame_bytes, do: @max_frame_bytes

  @doc "Accepted `audio_format` names."
  def audio_formats, do: Map.keys(@formats)

  @doc "Codec state for one session."
  def new, do: %{phase: :await_start, audio_format: nil}

  @impl SalixVoice.Carrier
  def decode({:text, payload}, state) do
    payload = IO.iodata_to_binary(payload)

    with true <- byte_size(payload) <= @max_text_bytes,
         {:ok, %{"type" => type} = message} when is_binary(type) <- Jason.decode(payload) do
      decode_message(type, message, state)
    else
      _ -> {:error, {:bad_frame, "text frames must be JSON objects with a type"}}
    end
  end

  def decode({:binary, payload}, %{phase: :started, audio_format: format} = state) do
    audio = IO.iodata_to_binary(payload)

    cond do
      byte_size(audio) > @max_frame_bytes ->
        {:error, {:bad_frame, "audio frames must be at most #{@max_frame_bytes} bytes"}}

      format == :pcm16_24k and rem(byte_size(audio), 2) != 0 ->
        {:error, {:bad_frame, "pcm16_24k frames must hold whole 16-bit samples"}}

      audio == "" ->
        {:ok, [], state}

      true ->
        {:ok, [{:audio, audio}], state}
    end
  end

  def decode({:binary, _payload}, _state),
    do: {:error, {:bad_frame, "audio before session.start"}}

  def decode(_frame, _state), do: {:error, {:bad_frame, "unsupported frame"}}

  defp decode_message("session.start", message, %{phase: :await_start} = state) do
    with {:ok, format} <- Map.fetch(@formats, message["audio_format"]),
         client when is_binary(client) and client != "" and byte_size(client) <= 128 <-
           message["client"],
         {:ok, display_name} <- display_name(message["display_name"]),
         {:ok, local} <- local_device_id(message) do
      start = %{
        audio_format: format,
        client: client,
        display_name: display_name,
        local_device_id: local,
        text_only?: message["text_only"] == true
      }

      {:ok, [{:start, start}], %{state | phase: :started, audio_format: format}}
    else
      _ ->
        {:error,
         {:bad_frame, "session.start needs audio_format (pcmu_8k or pcm16_24k) and a client name"}}
    end
  end

  defp decode_message("session.resume", message, %{phase: :await_start} = state) do
    with {:ok, format} <- Map.fetch(@formats, message["audio_format"]),
         client when is_binary(client) and client != "" and byte_size(client) <= 128 <-
           message["client"],
         token when is_binary(token) and token != "" and byte_size(token) <= 256 <-
           message["resume_token"],
         {:ok, local} <- local_device_id(message) do
      resume = %{audio_format: format, client: client, resume_token: token}

      {:ok, [{:resume, Map.put(resume, :local_device_id, local)}],
       %{state | phase: :started, audio_format: format}}
    else
      _ ->
        {:error,
         {:bad_frame, "session.resume needs resume_token, audio_format and a client name"}}
    end
  end

  defp decode_message(type, _message, _state) when type in ["session.start", "session.resume"],
    do: {:error, {:bad_frame, "#{type} after the session started"}}

  defp decode_message(_type, _message, %{phase: :await_start}),
    do: {:error, {:bad_frame, "the first frame must be session.start"}}

  defp decode_message("output.played", %{"name" => name}, state) when is_binary(name),
    do: {:ok, [{:mark_played, name}], state}

  defp decode_message("session.end", _message, state),
    do: {:ok, [{:hangup, :caller_hangup}], state}

  defp decode_message("client.metrics", message, state) do
    metrics =
      for {key, name} <- @metrics,
          value = message[key],
          is_number(value) and value >= 0,
          into: %{},
          do: {name, min(trunc(value), 3_600_000)}

    if metrics == %{}, do: {:ok, [], state}, else: {:ok, [{:metrics, metrics}], state}
  end

  defp decode_message("call.mode", message, state) do
    with {:ok, mode} <- Map.fetch(@modes, message["mode"]),
         {:ok, device_id} <- parse_device_id(message) do
      {:ok, [{:call_mode, %{mode: mode, device_id: device_id}}], state}
    else
      _ -> {:ok, [], state}
    end
  end

  defp decode_message("call.command", %{"text" => text} = message, state) when is_binary(text) do
    with trimmed when trimmed != "" and byte_size(trimmed) <= @max_command_bytes <-
           String.trim(text),
         {:ok, device_id} <- parse_device_id(message),
         {:ok, request_id} <- parse_client_request_id(message) do
      {:ok,
       [
         {:call_command,
          %{
            text: trimmed,
            device_id: device_id,
            client_request_id: request_id,
            active_app: parse_active_app(message)
          }}
       ], state}
    else
      _ -> {:ok, [], state}
    end
  end

  defp decode_message("call.command", _message, state), do: {:ok, [], state}

  defp decode_message("call.task_cancelled", message, state) do
    with {:ok, delegation_id} <- bounded_id(message["delegation_id"]),
         {:ok, task_id} <- bounded_id(message["task_id"]) do
      {:ok, [{:task_cancelled, %{delegation_id: delegation_id, task_id: task_id}}], state}
    else
      _ -> {:ok, [], state}
    end
  end

  defp decode_message("call.local_device", message, state) do
    case parse_device_id(message, "local_device_id") do
      {:ok, device_id} when is_binary(device_id) and device_id != "" ->
        {:ok, [{:call_local_device, device_id}], state}

      _ ->
        {:ok, [], state}
    end
  end

  defp decode_message(_type, _message, state), do: {:ok, [], state}

  defp bounded_id(value) when is_binary(value) do
    case String.trim(value) do
      trimmed when trimmed != "" and byte_size(trimmed) <= @max_task_id_bytes -> {:ok, trimmed}
      _ -> :error
    end
  end

  defp bounded_id(_value), do: :error

  defp local_device_id(%{"local_device_id" => nil}), do: {:ok, nil}
  defp local_device_id(message), do: parse_device_id(message, "local_device_id")

  defp parse_device_id(message, key \\ "device_id") do
    case Map.fetch(message, key) do
      :error ->
        {:ok, nil}

      {:ok, id} when is_binary(id) ->
        trimmed = String.trim(id)
        if Regex.match?(@device_id_regex, trimmed), do: {:ok, trimmed}, else: :error

      {:ok, _} ->
        :error
    end
  end

  # The client's own id for a command, echoed on its delegation's updates.
  defp parse_client_request_id(message) do
    case Map.fetch(message, "client_request_id") do
      :error ->
        {:ok, nil}

      {:ok, id} when is_binary(id) ->
        if Regex.match?(@client_request_id_regex, id), do: {:ok, id}, else: :error

      {:ok, _} ->
        :error
    end
  end

  # Optional frontmost application name on `call.command`; control characters and newlines are
  # normalized to spaces and malformed/oversized values are ignored without rejecting the frame.
  defp parse_active_app(%{"active_app" => value}) when is_binary(value) do
    if String.valid?(value) do
      cleaned =
        value
        |> String.replace(~r/[\r\n\x00-\x1F\x7F]+/u, " ")
        |> String.trim()

      if cleaned != "" and byte_size(cleaned) <= @max_active_app_bytes, do: cleaned, else: nil
    else
      nil
    end
  end

  defp parse_active_app(_message), do: nil

  defp display_name(nil), do: {:ok, nil}

  defp display_name(name) when is_binary(name) and byte_size(name) <= 128 do
    case String.trim(name) do
      "" -> {:ok, nil}
      name -> {:ok, name}
    end
  end

  defp display_name(_name), do: :error

  @impl SalixVoice.Carrier
  def encode({:started, info}, state) when is_map(info) do
    {[
       json(
         %{
           "type" => "session.started",
           "call_id" => info[:call_id],
           "audio_format" => format_name(info[:audio_format]),
           "max_duration_s" => info[:max_duration_s],
           "resumed" => info[:resumed] == true
         }
         |> put_present("agent_name", info[:agent_name])
         |> put_present("router_call", info[:router_call])
         |> put_present("resume_token", info[:resume_token])
       )
     ], state}
  end

  def encode({:identity, agent_name, router_call?}, state) when is_binary(agent_name) do
    {[
       json(%{
         "type" => "call.identity",
         "agent_name" => agent_name,
         "router_call" => router_call? == true
       })
     ], state}
  end

  def encode({:call_state, call_state}, state)
      when call_state in [:listening, :speaking, :thinking, :working],
      do: {[json(%{"type" => "call.state", "state" => Atom.to_string(call_state)})], state}

  def encode({:call_mode, mode, device_id}, state) when mode in [:cua, :voice] do
    {[
       json(
         %{"type" => "call.mode", "mode" => Atom.to_string(mode)}
         |> put_text("device_id", device_id)
       )
     ], state}
  end

  def encode({:delegation, %{delegation_id: id, status: status} = update}, state)
      when is_binary(id) and status in ["started", "progress", "done", "failed"] do
    {[
       json(
         %{"type" => "delegation.updated", "delegation_id" => id, "status" => status}
         |> put_text("summary", update[:summary])
         |> put_text("task_id", update[:task_id])
         |> put_text("task_title", update[:task_title])
         |> put_text("client_request_id", update[:client_request_id])
       )
     ], state}
  end

  def encode({:file, %{id: id, device_id: device_id, path: path} = file}, state) do
    {[
       json(
         %{"type" => "call.file", "id" => id, "device_id" => device_id, "path" => path}
         |> put_text("label", file[:label])
       )
     ], state}
  end

  def encode({:audio, audio}, state) when is_binary(audio) do
    {chunks(audio, []), state}
  end

  def encode(:clear, state), do: {[json(%{"type" => "output.clear"})], state}

  def encode({:mark, name}, state) when is_binary(name),
    do: {[json(%{"type" => "output.mark", "name" => name})], state}

  def encode({:transcript, role, text, final?}, state) when is_binary(text) do
    {[
       json(%{
         "type" => "transcript",
         "role" => to_string(role),
         "text" => text,
         "final" => final?
       })
     ], state}
  end

  def encode({:end, reason}, state), do: encode({:end, reason, nil}, state)

  def encode({:end, reason, duration_s}, state) do
    {[
       json(
         %{"type" => "session.ended", "reason" => reason_name(reason)}
         |> put_present("duration_s", duration_s)
       )
     ], %{state | phase: :ended}}
  end

  # `code` is the integer close code that follows the frame; a reason atom is
  # mapped with `close_code/1`.
  def encode({:error, code, message}, state) do
    code = if is_integer(code), do: code, else: close_code(code)
    {[json(%{"type" => "error", "code" => code, "message" => message})], state}
  end

  def encode(_command, state), do: {[], state}

  @doc """
  The WebSocket close code for an end or error reason. Unknown reasons map to
  1000 for a clean end.
  """
  @spec close_code(atom()) :: 1000 | 4400 | 4401 | 4404 | 4408 | 4409 | 4410 | 4503
  def close_code(reason) when reason in [:bad_frame, :too_fast], do: 4400
  def close_code(:revoked), do: 4401
  def close_code(:resume_expired), do: 4404
  def close_code(reason) when reason in [:start_timeout, :idle_timeout, :pong_timeout], do: 4408
  def close_code(:busy), do: 4409
  def close_code(:slow_reader), do: 4410

  def close_code(reason)
      when reason in [
             :draining,
             :model_error,
             :unavailable,
             :node_full,
             :disabled,
             :not_configured
           ],
      do: 4503

  def close_code(_reason), do: 1000

  @doc "Wire name of an end reason."
  def reason_name(reason) when is_atom(reason), do: Atom.to_string(reason)
  def reason_name(reason) when is_binary(reason), do: reason
  def reason_name(_reason), do: "other"

  defp format_name(format) when is_atom(format) and not is_nil(format), do: Atom.to_string(format)
  defp format_name(format), do: format

  defp chunks(<<>>, acc), do: Enum.reverse(acc)

  defp chunks(<<chunk::binary-size(@max_frame_bytes), rest::binary>>, acc),
    do: chunks(rest, [{:binary, chunk} | acc])

  defp chunks(rest, acc), do: Enum.reverse([{:binary, rest} | acc])

  defp json(map), do: {:text, Jason.encode!(map)}

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp put_text(map, key, value) when is_binary(value) and value != "",
    do: Map.put(map, key, value)

  defp put_text(map, _key, _value), do: map
end
