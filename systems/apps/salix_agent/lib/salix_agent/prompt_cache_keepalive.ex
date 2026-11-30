defmodule SalixAgent.PromptCacheKeepalive do
  @moduledoc """
  Per-session idle KV-cache keepalive for short-TTL implicit-caching models
  (such as `gemini-4-*`).

  Owned in memory by `SalixAgent.InternalSessionActor`. Router sessions arm
  keepalive after both `:final` and `{:async_tools_started, _}` rounds; worker
  sessions arm keepalive only while waiting on `{:async_tools_started, _}` and
  stop as soon as the round reaches `:final` so completed one-shot workers do
  not keep pinging.

  When eligible (`gemini-4-*` with `>= min_prompt_tokens` and within
  `max_request_bytes`), this helper arms a single `SystemsClock` timer
  (`interval_ms`, default 285 s / 4m45s). While the session stays idle (or
  waiting on async tools), it dispatches an out-of-band, non-polluting
  `SalixAgent.LLM.complete/4` call reusing the exact previous wire prefix with
  `max_tokens: 1`, never mutating `InternalSessionStore` or the session driver.

  Cardinality and bounds:
  - At most 1 armed timer and 0..1 in-flight keepalive request per resident
    eligible `InternalSessionActor`; no global scan or cross-session fan-out.
  - Bounded to `max_pings` consecutive idle pings (default 10, ~47.5 min) and
    `max_request_bytes` retained payload size (default 2 MB).
  - Any real inbound wake, round start, compaction, transcript edit, or actor
    termination immediately cancels the timer and terminates any in-flight ping.
  - Does not mark the actor busy for `SalixAgent.SessionResidency` eviction.
  - Fail-open: any provider/transport/fencing error or cache miss stops
    keepalive silently.
  """

  require Logger

  alias SalixAgent.{Control, LLM, OwnershipCell}

  @default_interval_ms 285_000
  @default_max_pings 10
  @default_min_prompt_tokens 30_000
  @default_ping_timeout_ms 30_000
  @default_max_request_bytes 2_000_000
  @default_max_concurrent_pings 32
  @default_model_prefixes ["gemini-4-"]
  @concurrency_table __MODULE__.InFlight

  @stripped_top_level_keys MapSet.new([
                             "max_tokens",
                             "max_completion_tokens",
                             "stream",
                             "stream_options"
                           ])

  defstruct [
    :timer,
    :token,
    :in_flight_token,
    :in_flight_pid,
    :snapshot,
    :scope,
    # `{at_ms, generation}` of the newest ping the provider confirmed. It
    # outlives `cancel/1`: the handover policy reads it as the newest cache
    # touch of that context generation (`SalixAgent.Handover.facts/3`).
    :touched,
    ping_count: 0,
    max_pings: @default_max_pings,
    interval_ms: @default_interval_ms
  ]

  @type scope :: :idle | :async_wait | nil

  @type t :: %__MODULE__{
          timer: reference() | nil,
          token: reference() | nil,
          in_flight_token: reference() | nil,
          in_flight_pid: pid() | nil,
          snapshot: map() | nil,
          scope: scope(),
          touched: {non_neg_integer(), non_neg_integer()} | nil,
          ping_count: non_neg_integer(),
          max_pings: non_neg_integer(),
          interval_ms: pos_integer()
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc false
  def create_table do
    if SystemsRuntime.ETS.whereis(@concurrency_table) == :undefined do
      _ =
        SystemsRuntime.ETS.new(@concurrency_table, [
          :named_table,
          :set,
          :public,
          write_concurrency: true
        ])

      SystemsRuntime.ETS.insert_new(@concurrency_table, {:in_flight, 0})
    end

    :ok
  end

  @doc false
  def in_flight_count do
    case SystemsRuntime.ETS.lookup(@concurrency_table, :in_flight) do
      [{:in_flight, n}] when is_integer(n) -> max(n, 0)
      _ -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc "True when prompt-cache keepalive is enabled via application config."
  @spec enabled?() :: boolean()
  def enabled? do
    case SystemsRuntime.get_env(:salix_agent, :prompt_cache_keepalive, []) do
      false -> false
      true -> true
      opts when is_list(opts) -> Keyword.get(opts, :enabled, true) == true
      opts when is_map(opts) -> Map.get(opts, :enabled, true) == true
      _ -> true
    end
  end

  @doc """
  Cancel any pending keepalive timer, terminate any in-flight ping task, and
  invalidate its token so a late response cannot re-arm a stale timer.
  """
  @spec cancel(t()) :: t()
  def cancel(%__MODULE__{timer: timer, in_flight_pid: pid, touched: touched}) do
    if is_reference(timer), do: SystemsClock.cancel_timer(timer)
    if is_pid(pid), do: SystemsRuntime.Proc.exit(pid, :kill)
    %__MODULE__{touched: touched}
  end

  @doc """
  The newest confirmed cache touch, `{at_ms, generation}`, or `nil`. Only a
  ping that the provider answered from its cache counts; a failed or
  unconfirmed ping never advances it. A handover starts a new generation, so
  a touch of an earlier generation no longer counts.
  """
  @spec touch(t()) :: {non_neg_integer(), non_neg_integer()} | nil
  def touch(%__MODULE__{touched: touched}), do: touched
  def touch(_state), do: nil

  @doc """
  Arm idle keepalive after a settled real LLM round when the model, protocol,
  prompt size, and wire request are eligible. Otherwise returns a cancelled
  state.
  """
  @spec arm(t(), map(), term(), %{agent_id: String.t(), session_id: String.t()}) :: t()
  def arm(
        %__MODULE__{} = state,
        pending,
        response,
        %{agent_id: agent_id, session_id: session_id} = identity
      )
      when is_map(pending) and is_binary(agent_id) and is_binary(session_id) do
    state = cancel(state)
    cfg = config()

    with true <- cfg.enabled,
         true <- cfg.max_pings > 0 and cfg.interval_ms > 0,
         :ok <- OwnershipCell.check(agent_id),
         llm_opts when is_map(llm_opts) or is_list(llm_opts) <- pending[:llm_opts],
         true <- eligible_model?(llm_opts, cfg.model_prefixes),
         true <- eligible_protocol?(llm_opts, response),
         prompt_tokens when is_integer(prompt_tokens) and prompt_tokens >= cfg.min_prompt_tokens <-
           extract_prompt_tokens(response),
         request_input <- pending[:request_input],
         specs when is_list(specs) <- pending[:specs] || [],
         true <- eligible_raw_request?(request_input),
         true <- within_byte_budget?(request_input, specs, cfg.max_request_bytes) do
      snapshot = %{
        agent_id: agent_id,
        session_id: session_id,
        request_input: request_input,
        specs: specs,
        ping_timeout_ms: cfg.ping_timeout_ms,
        max_concurrent_pings: cfg.max_concurrent_pings,
        generation: Map.get(identity, :generation),
        llm_opts: build_ping_llm_opts(llm_opts, pending[:meter_ctx], cfg.ping_timeout_ms)
      }

      schedule_next(%__MODULE__{
        state
        | snapshot: snapshot,
          scope: Map.get(identity, :scope, :idle),
          ping_count: 0,
          max_pings: cfg.max_pings,
          interval_ms: cfg.interval_ms
      })
    else
      _ -> state
    end
  rescue
    _ -> cancel(state)
  end

  def arm(%__MODULE__{} = state, _pending, _response, _identity), do: cancel(state)

  @doc """
  Handle a fired `{:prompt_cache_keepalive_ping, token}` message inside
  `InternalSessionActor`.
  """
  @spec handle_tick(t(), reference(), boolean()) :: t()
  def handle_tick(%__MODULE__{token: expected} = state, token, idle?)
      when is_reference(expected) and token == expected do
    cond do
      not idle? ->
        cancel(state)

      is_nil(state.snapshot) or state.ping_count >= state.max_pings ->
        cancel(state)

      true ->
        snapshot = state.snapshot
        max_concurrent = Map.get(snapshot, :max_concurrent_pings, @default_max_concurrent_pings)

        case acquire_slot(max_concurrent) do
          :ok ->
            next_ping = state.ping_count + 1
            run_token = SystemsRuntime.Proc.make_ref()
            owner = SystemsRuntime.Proc.self()
            ping_timeout_ms = Map.get(snapshot, :ping_timeout_ms, @default_ping_timeout_ms)

            {:ok, pid} =
              SystemsRuntime.Task.start(fn ->
                outcome = dispatch_ping(snapshot, next_ping, owner)

                SystemsRuntime.Proc.send(
                  owner,
                  {:prompt_cache_keepalive_result, run_token, outcome}
                )
              end)

            # Tie the unlinked ping task's lifetime to `owner` and a unified
            # `SystemsClock` deadline covering every transport (Req,
            # SubscriptionWorker, AccountPool), and always release the
            # concurrency slot once the ping exits.
            {:ok, _guard} =
              SystemsRuntime.Task.start(fn ->
                owner_ref = SystemsRuntime.Proc.monitor(owner)
                ping_ref = SystemsRuntime.Proc.monitor(pid)

                deadline =
                  SystemsClock.send_after(
                    SystemsRuntime.Proc.self(),
                    :ping_timeout,
                    ping_timeout_ms
                  )

                try do
                  receive do
                    {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
                      SystemsRuntime.Proc.exit(pid, :kill)

                    :ping_timeout ->
                      SystemsRuntime.Proc.exit(pid, :kill)

                      SystemsRuntime.Proc.send(
                        owner,
                        {:prompt_cache_keepalive_result, run_token, :error}
                      )

                    {:DOWN, ^ping_ref, :process, ^pid, _reason} ->
                      :ok
                  end
                after
                  SystemsClock.cancel_timer(deadline)
                  release_slot()
                end
              end)

            %{
              state
              | timer: nil,
                token: nil,
                in_flight_token: run_token,
                in_flight_pid: pid,
                ping_count: next_ping
            }

          :saturated ->
            cancel(state)
        end
    end
  end

  def handle_tick(%__MODULE__{} = state, _stale_token, _idle?), do: state

  @doc """
  Handle a `{:prompt_cache_keepalive_result, token, outcome}` reply from the
  background ping task.
  """
  @spec handle_result(t(), reference(), :ok | :error, boolean()) :: t()
  def handle_result(%__MODULE__{in_flight_token: expected} = state, token, outcome, idle?)
      when is_reference(expected) and token == expected do
    state = %{state | in_flight_token: nil, in_flight_pid: nil}
    state = if outcome == :ok, do: touched(state), else: state

    if outcome == :ok and idle? and is_map(state.snapshot) and state.ping_count < state.max_pings do
      schedule_next(state)
    else
      cancel(state)
    end
  end

  def handle_result(%__MODULE__{} = state, _stale_token, _outcome, _idle?), do: state

  defp touched(%__MODULE__{snapshot: %{generation: generation}} = state)
       when is_integer(generation),
       do: %{state | touched: {SystemsClock.system_time(:millisecond), generation}}

  defp touched(state), do: state

  @doc false
  @spec build_ping_request(term(), [map()]) ::
          {:ok, LLM.provider_request(), [map()]} | :skip
  def build_ping_request({:encoded_provider_request, "chat", body_json}, _specs)
      when is_binary(body_json) do
    case patch_chat_json(body_json) do
      {:ok, ping_json} -> {:ok, {:encoded_provider_request, "chat", ping_json}, []}
      :skip -> :skip
    end
  end

  def build_ping_request([%{} | _] = messages, specs) when is_list(specs) do
    {:ok, messages, specs}
  end

  def build_ping_request(_request_input, _specs), do: :skip

  @doc false
  @spec eligible_model?(map() | keyword(), [String.t()]) :: boolean()
  def eligible_model?(llm_opts, prefixes) when is_list(prefixes) do
    case opt(llm_opts, :model) || opt(llm_opts, :catalog_model) do
      model when is_binary(model) ->
        normalized = normalize_model_name(model)

        normalized != "" and
          Enum.any?(prefixes, fn prefix ->
            is_binary(prefix) and prefix != "" and
              String.starts_with?(normalized, String.downcase(prefix))
          end)

      _ ->
        false
    end
  end

  def eligible_model?(_llm_opts, _prefixes), do: false

  @doc false
  @spec build_ping_llm_opts(map() | keyword(), map() | nil, pos_integer()) :: map() | keyword()
  def build_ping_llm_opts(llm_opts, meter_ctx, ping_timeout_ms \\ @default_ping_timeout_ms) do
    billing_context =
      case meter_ctx do
        %{billing_context: %{} = bc} when map_size(bc) > 0 -> bc
        _ -> opt(llm_opts, :billing_context)
      end

    model_purpose =
      case meter_ctx do
        %{model_purpose: purpose} when not is_nil(purpose) -> purpose
        _ -> opt(llm_opts, :model_purpose) || :agent_main
      end

    cleaned =
      llm_opts
      |> drop_opts([
        :metering_disabled,
        :on_tool_delta,
        :on_reasoning_delta,
        :platform_admit,
        :max_tokens,
        :max_completion_tokens,
        :receive_timeout
      ])
      |> put_opt(:max_tokens, 1)
      |> put_opt(:transport_retry, false)
      |> put_opt(:receive_timeout, ping_timeout_ms)
      |> put_opt(:exclude_protocols, ["anthropic"])
      |> put_opt(:entrypoint, "cache_keepalive")
      |> put_opt(:actor_type, "system")
      |> put_opt(:model_purpose, model_purpose)

    if is_map(billing_context) and map_size(billing_context) > 0 do
      put_opt(cleaned, :billing_context, billing_context)
    else
      cleaned
    end
  end

  # ---- internal helpers ----

  defp eligible_raw_request?({:encoded_provider_request, "chat", body_json})
       when is_binary(body_json) and byte_size(body_json) > 0,
       do: true

  defp eligible_raw_request?([%{} | _]), do: true
  defp eligible_raw_request?(_), do: false

  defp acquire_slot(max_concurrent) when is_integer(max_concurrent) and max_concurrent > 0 do
    case SystemsRuntime.ETS.whereis(@concurrency_table) do
      :undefined ->
        :ok

      _tid ->
        count =
          SystemsRuntime.ETS.update_counter(
            @concurrency_table,
            :in_flight,
            {2, 1},
            {:in_flight, 0}
          )

        if count <= max_concurrent do
          :ok
        else
          release_slot()
          :saturated
        end
    end
  rescue
    ArgumentError -> :ok
  end

  defp acquire_slot(_), do: :saturated

  defp release_slot do
    case SystemsRuntime.ETS.whereis(@concurrency_table) do
      :undefined ->
        :ok

      _tid ->
        _ =
          SystemsRuntime.ETS.update_counter(
            @concurrency_table,
            :in_flight,
            {2, -1, 0, 0},
            {:in_flight, 0}
          )

        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp eligible_protocol?(llm_opts, response) do
    opts_protocol = opt(llm_opts, :protocol)
    meta = response_meta(response)
    resp_protocol = meta["protocol"] || meta[:protocol]
    opts_protocol != "anthropic" and resp_protocol != "anthropic"
  end

  defp within_byte_budget?({:encoded_provider_request, _protocol, body_json}, _tools, max_bytes)
       when is_binary(body_json) do
    byte_size(body_json) <= max_bytes
  end

  defp within_byte_budget?(messages, tools, max_bytes) do
    :erlang.external_size({messages, tools}) <= max_bytes
  end

  defp schedule_next(%__MODULE__{interval_ms: interval_ms} = state) do
    token = SystemsRuntime.Proc.make_ref()

    timer =
      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        {:prompt_cache_keepalive_ping, token},
        interval_ms
      )

    %{state | timer: timer, token: token}
  end

  defp dispatch_ping(
         %{
           agent_id: agent_id,
           session_id: session_id,
           request_input: request_input,
           specs: specs,
           llm_opts: llm_opts
         },
         ping_num,
         owner
       ) do
    with true <- SystemsRuntime.Proc.alive?(owner),
         :ok <- OwnershipCell.check(agent_id),
         :ok <- Control.ensure_not_stopped(agent_id),
         {:ok, request, tools} <- build_ping_request(request_input, specs) do
      identity = [
        agent_id: agent_id,
        session_id: session_id,
        round_id: "keepalive:#{ping_num}"
      ]

      case LLM.complete(request, tools, llm_opts, identity) do
        {:error, _meta} ->
          :error

        response ->
          if ping_cache_hit?(response), do: :ok, else: :error
      end
    else
      _ -> :error
    end
  rescue
    exception ->
      Logger.debug("prompt cache keepalive ping raised: #{Exception.message(exception)}")
      :error
  catch
    _kind, _reason -> :error
  end

  # Fail-closed: only continue pinging when the response explicitly reports
  # positive cached tokens. Missing usage or 0 cached tokens stops keepalive so
  # an uncached session never burns repeated full-price pings.
  defp ping_cache_hit?(response) do
    meta = response_meta(response)
    usage = meta["usage"] || meta[:usage]

    if is_map(usage) do
      cached =
        usage["cache_read_input_tokens"] ||
          usage[:cache_read_input_tokens] ||
          get_in(usage, ["prompt_tokens_details", "cached_tokens"]) ||
          get_in(usage, [:prompt_tokens_details, :cached_tokens])

      is_integer(cached) and cached > 0
    else
      false
    end
  end

  # Patch top-level scalar fields of an encoded OpenAI-chat JSON object without
  # decoding or re-encoding `messages`, `tools`, or any nested object. That
  # preserves byte-for-byte prefix stability for every nested JSON key order.
  defp patch_chat_json(json) when is_binary(json) do
    size = byte_size(json)
    pos = skip_ws(json, 0, size)

    if pos < size and :binary.at(json, pos) == ?{ do
      case scan_top_level_pairs(json, pos + 1, size, [], false) do
        {:ok, kept_pairs, true} ->
          parts = Enum.reverse(kept_pairs) ++ ["\"stream\":false", "\"max_tokens\":1"]
          {:ok, IO.iodata_to_binary(["{", Enum.intersperse(parts, ","), "}"])}

        _ ->
          :skip
      end
    else
      :skip
    end
  end

  defp scan_top_level_pairs(json, pos, size, acc, has_messages?) do
    pos = skip_ws(json, pos, size)

    cond do
      pos >= size ->
        :error

      :binary.at(json, pos) == ?} ->
        if skip_ws(json, pos + 1, size) == size, do: {:ok, acc, has_messages?}, else: :error

      true ->
        read_pair(json, pos, size, acc, has_messages?)
    end
  end

  defp read_pair(json, pos, size, acc, has_messages?) do
    pair_start = pos

    with {:ok, key_end} <- scan_string(json, pos, size),
         {:ok, key} <- Jason.decode(binary_part(json, pos, key_end - pos)),
         true <- is_binary(key),
         colon_pos <- skip_ws(json, key_end, size),
         true <- colon_pos < size and :binary.at(json, colon_pos) == ?:,
         val_start <- skip_ws(json, colon_pos + 1, size),
         {:ok, val_end} <- scan_value(json, val_start, size) do
      has_messages? =
        has_messages? or
          (key == "messages" and non_empty_json_array?(json, val_start, val_end))

      acc =
        if MapSet.member?(@stripped_top_level_keys, key) do
          acc
        else
          [binary_part(json, pair_start, val_end - pair_start) | acc]
        end

      after_val = skip_ws(json, val_end, size)

      cond do
        after_val >= size ->
          :error

        :binary.at(json, after_val) == ?, ->
          next_pos = skip_ws(json, after_val + 1, size)

          if next_pos < size and :binary.at(json, next_pos) == ?\",
            do: read_pair(json, next_pos, size, acc, has_messages?),
            else: :error

        :binary.at(json, after_val) == ?} ->
          if skip_ws(json, after_val + 1, size) == size,
            do: {:ok, acc, has_messages?},
            else: :error

        true ->
          :error
      end
    else
      _ -> :error
    end
  end

  defp non_empty_json_array?(json, start_pos, end_pos) do
    if start_pos < end_pos and :binary.at(json, start_pos) == ?[ do
      inner = skip_ws(json, start_pos + 1, end_pos)
      inner < end_pos and :binary.at(json, inner) != ?]
    else
      false
    end
  end

  defp scan_value(json, pos, size) when pos < size do
    case :binary.at(json, pos) do
      ?\" -> scan_string(json, pos, size)
      ?{ -> scan_composite(json, pos + 1, size, ?{, ?}, 1)
      ?[ -> scan_composite(json, pos + 1, size, ?[, ?], 1)
      _ -> scan_primitive(json, pos, size)
    end
  end

  defp scan_value(_json, _pos, _size), do: :error

  defp scan_string(json, pos, size) when pos < size do
    if :binary.at(json, pos) == ?\" do
      scan_string_body(json, pos + 1, size)
    else
      :error
    end
  end

  defp scan_string(_json, _pos, _size), do: :error

  defp scan_string_body(_json, pos, size) when pos >= size, do: :error

  defp scan_string_body(json, pos, size) do
    case :binary.at(json, pos) do
      ?\" -> {:ok, pos + 1}
      ?\\ -> if pos + 1 < size, do: scan_string_body(json, pos + 2, size), else: :error
      _ -> scan_string_body(json, pos + 1, size)
    end
  end

  defp scan_composite(_json, pos, _size, _open, _close, 0), do: {:ok, pos}
  defp scan_composite(_json, pos, size, _open, _close, _depth) when pos >= size, do: :error

  defp scan_composite(json, pos, size, open, close, depth) do
    case :binary.at(json, pos) do
      ?\" ->
        case scan_string_body(json, pos + 1, size) do
          {:ok, next_pos} -> scan_composite(json, next_pos, size, open, close, depth)
          :error -> :error
        end

      ^open ->
        scan_composite(json, pos + 1, size, open, close, depth + 1)

      ^close ->
        scan_composite(json, pos + 1, size, open, close, depth - 1)

      _ ->
        scan_composite(json, pos + 1, size, open, close, depth)
    end
  end

  defp scan_primitive(json, pos, size) do
    end_pos = advance_primitive(json, pos, size)
    if end_pos > pos, do: {:ok, end_pos}, else: :error
  end

  defp advance_primitive(json, pos, size) when pos < size do
    case :binary.at(json, pos) do
      c when c in [?\s, ?\t, ?\n, ?\r, ?,, ?}, ?]] -> pos
      _ -> advance_primitive(json, pos + 1, size)
    end
  end

  defp advance_primitive(_json, pos, _size), do: pos

  defp skip_ws(json, pos, size) when pos < size do
    case :binary.at(json, pos) do
      c when c in [?\s, ?\t, ?\n, ?\r] -> skip_ws(json, pos + 1, size)
      _ -> pos
    end
  end

  defp skip_ws(_json, pos, _size), do: pos

  defp extract_prompt_tokens(response) do
    meta = response_meta(response)
    usage = meta["usage"] || meta[:usage]

    if is_map(usage) do
      usage["prompt_tokens"] ||
        usage[:prompt_tokens] ||
        usage["input_tokens"] ||
        usage[:input_tokens]
    end
  end

  defp response_meta({:final, _content, meta}) when is_map(meta), do: meta
  defp response_meta({:final, _content, _provider_meta, meta}) when is_map(meta), do: meta

  defp response_meta({:assistant, _content, _calls, _provider_meta, meta}) when is_map(meta),
    do: meta

  defp response_meta(_), do: %{}

  defp normalize_model_name(model) do
    model
    |> String.trim()
    |> String.downcase()
    |> String.split("/")
    |> List.last()
    |> Kernel.||("")
  end

  defp config do
    raw = SystemsRuntime.get_env(:salix_agent, :prompt_cache_keepalive, [])

    case raw do
      false ->
        %{
          enabled: false,
          interval_ms: @default_interval_ms,
          max_pings: @default_max_pings,
          min_prompt_tokens: @default_min_prompt_tokens,
          ping_timeout_ms: @default_ping_timeout_ms,
          max_request_bytes: @default_max_request_bytes,
          max_concurrent_pings: @default_max_concurrent_pings,
          model_prefixes: @default_model_prefixes
        }

      true ->
        %{
          enabled: true,
          interval_ms: @default_interval_ms,
          max_pings: @default_max_pings,
          min_prompt_tokens: @default_min_prompt_tokens,
          ping_timeout_ms: @default_ping_timeout_ms,
          max_request_bytes: @default_max_request_bytes,
          max_concurrent_pings: @default_max_concurrent_pings,
          model_prefixes: @default_model_prefixes
        }

      opts when is_list(opts) or is_map(opts) ->
        %{
          enabled: opt(opts, :enabled) != false,
          interval_ms: positive_int(opt(opts, :interval_ms), @default_interval_ms),
          max_pings: non_neg_int(opt(opts, :max_pings), @default_max_pings),
          min_prompt_tokens:
            non_neg_int(opt(opts, :min_prompt_tokens), @default_min_prompt_tokens),
          ping_timeout_ms: positive_int(opt(opts, :ping_timeout_ms), @default_ping_timeout_ms),
          max_request_bytes:
            positive_int(opt(opts, :max_request_bytes), @default_max_request_bytes),
          max_concurrent_pings:
            positive_int(opt(opts, :max_concurrent_pings), @default_max_concurrent_pings),
          model_prefixes:
            case opt(opts, :model_prefixes) do
              list when is_list(list) -> list
              _ -> @default_model_prefixes
            end
        }

      _ ->
        %{
          enabled: true,
          interval_ms: @default_interval_ms,
          max_pings: @default_max_pings,
          min_prompt_tokens: @default_min_prompt_tokens,
          ping_timeout_ms: @default_ping_timeout_ms,
          max_request_bytes: @default_max_request_bytes,
          max_concurrent_pings: @default_max_concurrent_pings,
          model_prefixes: @default_model_prefixes
        }
    end
  end

  defp positive_int(v, _default) when is_integer(v) and v > 0, do: v
  defp positive_int(_v, default), do: default

  defp non_neg_int(v, _default) when is_integer(v) and v >= 0, do: v
  defp non_neg_int(_v, default), do: default

  defp opt(opts, key) when is_map(opts) do
    case Map.fetch(opts, key) do
      {:ok, val} -> val
      :error -> Map.get(opts, Atom.to_string(key))
    end
  end

  defp opt(opts, key) when is_list(opts), do: Keyword.get(opts, key)
  defp opt(_opts, _key), do: nil

  defp string_keyed_map?(opts) when is_map(opts) do
    Enum.any?(Map.keys(opts), &is_binary/1)
  end

  defp put_opt(opts, key, value) when is_list(opts), do: Keyword.put(opts, key, value)

  defp put_opt(opts, key, value) when is_map(opts) do
    str_key = Atom.to_string(key)
    cleaned = opts |> Map.delete(key) |> Map.delete(str_key)

    if string_keyed_map?(opts) do
      Map.put(cleaned, str_key, value)
    else
      Map.put(cleaned, key, value)
    end
  end

  defp drop_opts(opts, keys) when is_list(opts), do: Keyword.drop(opts, keys)

  defp drop_opts(opts, keys) when is_map(opts) do
    str_keys = Enum.map(keys, &Atom.to_string/1)
    Map.drop(opts, keys ++ str_keys)
  end
end
