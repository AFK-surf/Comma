defmodule SalixEnv.Protocol do
  @moduledoc """
  The connector wire envelope — the Salix port of willow's `EnvMessage`
  (`internal/environ/protocol.go`). One JSON object per WebSocket text frame,
  shared by every message in both directions:

      %{
        "id"      => correlation uuid (request/response pairs),
        "type"    => "request" | "response" | "error" | "stream"
                     | "response_chunk" | "metadata" | "heartbeat",
        "method"  => RPC method ("exec", "read", "write", "computer_use", …),
        "params"  => method params (request),
        "result"  => method result (response),
        "error"   => error string (type "error"),
        "stream"  => %{"channel","data"(base64),"eof","seq"} (incremental output),
        # response_chunk-only (an HTTP request with response_mode "chunks"):
        "seq"      => frame number from 0,
        "data_b64" => base64 body bytes,
        # metadata-only:
        "skills"       => [...],
        "capabilities" => %{...},
        "system_info"  => %{...}   # host facts (OS, hostname, CPU, memory)
      }

  Salix replaces willow's NATS request/reply with a direct BEAM round trip
  (`SalixEnv.Bridge` → the socket-owning process), so the `agent_id` / `async`
  routing fields willow needs for NATS are not part of this envelope. The
  connector protocol itself is otherwise wire-identical, so a willow-style
  connector needs only its transport swapped.

  Per-method timeouts mirror willow's `internal/environ/client.go`.
  """

  @timeouts %{
    "read" => 30_000,
    "write" => 30_000,
    "read_stream" => 60_000,
    "read_ref" => 60_000,
    "meeting_artifact_read" => 90_000,
    "write_stream" => 60_000,
    "delete" => 30_000,
    "stat" => 30_000,
    "list" => 30_000,
    "find_files" => 15_000,
    "glob" => 60_000,
    "grep" => 60_000,
    "exec" => 120_000,
    "process_start" => 30_000,
    "process_list" => 30_000,
    "process_write" => 30_000,
    "process_tail" => 35_000,
    "process_stop" => 30_000,
    "http_request" => 120_000,
    "lan_http_request" => 40_000,
    # A gateway HTTP request whose body returns in `response_chunk` frames.
    # The T-Circle allows the whole transfer 110 seconds: it paces frames
    # during a voice call. The connector socket also times out each gap
    # between frames.
    "http_request_chunks" => 120_000,
    # The gateway dials for at most 15 seconds.
    "lan_tcp_dial" => 20_000,
    # The gateway's discovery window is at most 8 seconds.
    "lan_discover" => 15_000,
    # The gateway collects UDP replies for at most 10 seconds.
    "udp_request" => 15_000,
    # A LAN script runs for its timeout_ms (at most 30 seconds).
    "lan_script" => 15_000,
    # Default for deployments without calendar autojoin (manual joins run in
    # no bounded task). Calendar deployments override this through
    # :protocol_timeouts with a bound derived from their configured
    # task_timeout_ms (ConfigJson.meeting_join_rpc_timeout_ms/1), so the RPC
    # returns strictly before the outer per-group task is killed for every
    # supported budget, not just the 30s default.
    "meeting_join" => 20_000,
    "meeting_session_status" => 15_000,
    "runtime_probe" => 30_000,
    "runtime_auth_read" => 30_000,
    "runtime_auth_status" => 30_000,
    "runtime_auth_verify" => 30_000,
    "runtime_auth_input_begin" => 30_000,
    "runtime_auth_input_submit" => 30_000,
    "runtime_auth_input_cancel" => 30_000,
    "runtime_auth_login_start" => 30_000,
    "runtime_auth_login_cancel" => 30_000,
    "computer_use" => 600_000,
    # Connector profile switching and cleanup have a combined 200-second budget.
    "android" => 220_000,
    # A simulator's screenshot (at most 20 s) or a swipe (at most 5 s), and the turn before it.
    "screen" => 60_000,
    "request_permission" => 30_000,
    "vmm.register" => 30_000,
    "vmm.phase" => 30_000,
    "vmm.record_boot" => 30_000,
    "vmm.retire" => 60_000,
    "vmm.reconcile" => 60_000,
    "vmm.observations" => 30_000,
    "vmm.workspace" => 95_000,
    "vmm.exec" => 95_000,
    "vmm.build_vm" => 300_000,
    "vmm.image_import" => 760_000,
    "vmm.image.import" => 760_000,
    "vmm.image.list" => 30_000,
    "vmm.container.create" => 95_000,
    "vmm.container.start" => 95_000,
    "vmm.container.list" => 30_000,
    "vmm.container.stop" => 95_000,
    "vmm.container.delete" => 95_000,
    "vmm.volume.create" => 60_000,
    "vmm.volume.list" => 30_000,
    "vmm.volume.delete" => 60_000,
    "vmm.process.start" => 30_000,
    "vmm.process.write" => 30_000,
    "vmm.process.tail" => 35_000,
    "vmm.process.stop" => 30_000,
    "vmm.stream_open" => 30_000,
    "vmm.stream_close" => 15_000
  }

  @default_timeout 30_000
  @meeting_artifact_timeout_contract %{
    setup_ms: 30_000,
    frame_ms: 250,
    request_slop_ms: 30_000,
    finalize_ms: 30_000,
    server_slop_ms: 30_000
  }

  @doc "A fresh correlation id (`req_` + url-safe random)."
  @spec new_id() :: String.t()
  def new_id,
    do: "req_" <> (SystemsRuntime.Proc.random_bytes(12) |> Base.url_encode64(padding: false))

  @doc "Build a request envelope for `method` with `params`."
  @spec request(String.t(), map(), String.t() | nil) :: map()
  def request(method, params, id \\ nil) do
    %{"id" => id || new_id(), "type" => "request", "method" => method, "params" => params}
  end

  @doc """
  Default timeout (ms) for `method`. `exec` honors a caller `timeout` (seconds)
  from params when larger than the floor, mirroring willow's user-provided
  exec deadline.
  """
  @spec timeout(String.t(), map()) :: pos_integer()
  def timeout(method, params \\ %{}) do
    base =
      configured_timeout(method) ||
        Map.get(@timeouts, method, @default_timeout) |> scale_timeout()

    cond do
      method == "meeting_artifact_read" ->
        meeting_artifact_timeout(params, base)

      method == "exec" and params["timeout"] ->
        timeout_from_param(params["timeout"], base)

      method in ["http_request", "lan_http_request"] and params["response_mode"] == "chunks" ->
        max(
          base,
          configured_timeout("http_request_chunks") ||
            scale_timeout(@timeouts["http_request_chunks"])
        )

      method in ["http_request", "lan_http_request"] and params["timeout_seconds"] ->
        timeout_from_param(params["timeout_seconds"], base)

      method == "lan_script" and is_integer(params["timeout_ms"]) and params["timeout_ms"] > 0 ->
        max(base, params["timeout_ms"] + 5_000)

      method == "vmm.exec" and is_integer(params["timeout_ms"]) and params["timeout_ms"] >= 1_000 ->
        max(base, min(params["timeout_ms"], 300_000) + 20_000)

      method == "vmm.process.tail" and is_integer(params["wait_ms"]) and params["wait_ms"] > 0 ->
        max(base, min(params["wait_ms"], 30_000) + 5_000)

      true ->
        process_tail_timeout(method, params, base)
    end
  end

  @doc false
  def meeting_artifact_request_timeout(params) when is_map(params) do
    timeout("meeting_artifact_read", params) + meeting_artifact_timeout_contract().request_slop_ms
  end

  @doc false
  def meeting_artifact_timeout_contract do
    configured = SystemsRuntime.get_env(:salix_env, :meeting_artifact_timeout_contract, %{})

    Enum.reduce(@meeting_artifact_timeout_contract, %{}, fn {key, default}, acc ->
      value = Map.get(configured, key, Map.get(configured, Atom.to_string(key), default))
      Map.put(acc, key, if(valid_contract_ms?(value), do: value, else: default))
    end)
  end

  defp process_tail_timeout("process_tail", params, base) do
    case params["wait_seconds"] do
      secs when is_integer(secs) and secs > 0 -> timeout_from_param(secs, base)
      secs when is_binary(secs) -> timeout_from_param(secs, base)
      _ -> base
    end
  end

  defp process_tail_timeout(_method, _params, base), do: base

  # Reverse streams are stop-and-wait at 64 KiB/frame. Budget 250 ms/frame
  # plus fixed setup/storage slop so every byte count accepted by the meeting
  # envelope remains achievable even when ACKs are deliberately delayed.
  defp meeting_artifact_timeout(params, base) do
    contract = meeting_artifact_timeout_contract()

    case params["expected_size"] do
      size when is_integer(size) and size >= 0 ->
        frames = div(size + 65_535, 65_536)
        max(base, contract.setup_ms + frames * contract.frame_ms)

      _ ->
        base
    end
  end

  defp valid_contract_ms?(value), do: is_integer(value) and value >= 0

  defp timeout_from_param(secs, base) when is_integer(secs) and secs > 0,
    do: max(base, secs * 1000 + 5_000)

  defp timeout_from_param(secs, base) when is_binary(secs),
    do: exec_timeout_from_string(secs, base)

  defp timeout_from_param(_secs, base), do: base

  defp configured_timeout(method) do
    :salix_env
    |> SystemsRuntime.get_env(:protocol_timeouts, %{})
    |> configured_timeout(method)
  end

  defp configured_timeout(overrides, method) when is_map(overrides) do
    overrides
    |> Map.get(method)
    |> positive_timeout()
  end

  defp configured_timeout(_, _), do: nil

  defp positive_timeout(timeout) when is_integer(timeout) and timeout > 0, do: timeout

  defp positive_timeout(timeout) when is_binary(timeout) do
    case Integer.parse(timeout) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp positive_timeout(_), do: nil

  defp exec_timeout_from_string(secs, base) do
    case Integer.parse(secs) do
      {n, _} when n > 0 -> max(base, n * 1000 + 5_000)
      _ -> base
    end
  end

  defp scale_timeout(ms) do
    factor = SystemsRuntime.get_env(:salix_env, :timeout_factor, 1)

    cond do
      is_integer(factor) and factor > 0 -> ms * factor
      is_float(factor) and factor > 0 -> round(ms * factor)
      true -> ms
    end
  end

  @doc "Encode an envelope to a JSON string (a single WebSocket text frame)."
  @spec encode(map()) :: String.t()
  def encode(message), do: Jason.encode!(message)

  @doc "Decode one frame. `{:ok, map}` or `{:error, reason}` (never raises)."
  @spec decode(binary()) :: {:ok, map()} | {:error, term()}
  def decode(frame) do
    case Jason.decode(frame) do
      {:ok, %{} = m} -> {:ok, m}
      {:ok, other} -> {:error, {:not_an_object, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  @stream_frame 2

  @doc """
  A stream frame whose chunk goes as its bytes in one binary WebSocket frame,
  never as base64: `<<2, json_length::32, json, bytes>>`, the JSON being the
  envelope without `stream.data`. Only for a peer that takes them (the station
  dials with `x-salix-connector-stream-frames: binary`; Salix says
  `binary_streams` on `connected`).
  """
  @spec encode_stream_binary(map(), binary()) :: binary()
  def encode_stream_binary(message, bytes) do
    head = Jason.encode!(message)
    <<@stream_frame, byte_size(head)::32, head::binary, bytes::binary>>
  end

  @doc """
  A binary stream frame as its envelope, the chunk's bytes under
  `stream.bytes`. `:not_stream` for any other binary frame.
  """
  @spec decode_stream_binary(binary()) :: {:ok, map()} | {:error, term()} | :not_stream
  def decode_stream_binary(<<@stream_frame, length::32, rest::binary>>)
      when byte_size(rest) >= length do
    <<head::binary-size(^length), bytes::binary>> = rest

    case decode(head) do
      {:ok, %{"stream" => %{} = stream} = m} ->
        {:ok, Map.put(m, "stream", stream |> Map.delete("data") |> Map.put("bytes", bytes))}

      {:ok, _other} ->
        {:error, :invalid_stream_frame}

      error ->
        error
    end
  end

  def decode_stream_binary(_frame), do: :not_stream

  @doc """
  A stream frame's chunk: its raw `bytes` (a binary frame) or its base64
  `data` (a JSON frame). `{:ok, nil}` when it carries none.
  """
  @spec stream_bytes(map()) :: {:ok, binary() | nil} | {:error, :invalid_base64}
  def stream_bytes(%{"bytes" => bytes}) when is_binary(bytes), do: {:ok, bytes}

  def stream_bytes(%{"data" => data}) when is_binary(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, :invalid_base64}
    end
  end

  def stream_bytes(_stream), do: {:ok, nil}

  @doc """
  Interpret a decoded response envelope as an RPC outcome:
  `{:ok, result_map}` | `{:error, error_string}`.
  """
  @spec outcome(map()) :: {:ok, map()} | {:error, String.t()}
  def outcome(%{"type" => "error"} = m), do: {:error, m["error"] || "remote error"}
  def outcome(%{"error" => e}) when is_binary(e) and e != "", do: {:error, e}

  def outcome(%{"result" => result}) when is_map(result), do: {:ok, result}
  def outcome(%{"result" => result}), do: {:ok, %{"value" => result}}
  def outcome(_), do: {:ok, %{}}
end
