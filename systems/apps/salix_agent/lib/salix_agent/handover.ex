defmodule SalixAgent.Handover do
  require SystemsRuntime.Proc

  @moduledoc """
  Context handover: a new context generation of the same Session, with no
  model call.

  A Session keeps its `session_id` and its append-only transcript. A handover
  writes one immutable `handover` event: the generation advances
  (`summary_sequence`), the watermark (`compacted_through`) moves to a
  tool-closed boundary before any unfinished input, and a fixed preamble with
  metadata only (no conversation text) replaces the earlier context. The agent
  reads back what it needs with `history.list`, `history.search`, and
  `history.get`.

  The verified kernel decides everything (`VerifiedKernel.Session.HandoverHost`
  and `HandoverPolicy`): whether a generation starts now, where it starts, and
  the events. This module passes the host's volatile facts (`facts/3`) and
  commits the kernel's events through the store.

  ## Triggers

  In priority order: a person asks (`handover`, or `clear`); a context overflow
  (once per rejected transcript watermark); the newest request of the
  generation used more than 90% of the window, or more than the optional soft
  `context_cap`; the next request goes to another profile, model, or protocol
  after a large request; the provider cache of the newest request expired and
  the context is worth rereading in a new generation (`cold_cache`). Automatic
  triggers read only model calls of the current generation, so a handover never
  triggers another one before the agent made a model call.

  ## Configuration

  `config :salix_agent, :handover` (every key optional):

    * `cold_cache` — Group default for cold-cache handover (default `true`).
    * `cold_threshold_usd` — reread cost threshold (default `1.0`); `0` hands
      over for every expired cache.
    * `context_cap` — `[{min_window, cap}]`: the soft cap for models whose
      window is at least `min_window` (default `[{1_000_000, 300_000}]`).
    * `cache_ttl_ms` — the cache time to live by protocol (`"anthropic"` and
      `"default"`); a Claude model on Anthropic, or on a route that names no
      protocol (the model catalog), uses one hour.

  The reread cost is the catalog reference price of an uncached reread
  (`SalixAgent.ModelReferencePrices`); a model without a reference price sends
  no cost.

  An Agent control record may override the Group default with its own
  `"handover"` map (`"cold_cache"`, `"cold_threshold_usd"`, `"context_cap"`).
  A Session may choose for itself (`handover_cold_cache`): `true` or `false`
  wins over every default.
  """

  require SalixAgent.InternalSession

  alias SalixAgent.InternalSession
  alias SalixAgent.InternalSessionFleet
  alias SalixAgent.InternalSessionStore
  alias SalixAgent.InternalSessionStore.Revision
  alias SalixAgent.ModelReferencePrices
  alias SalixAgent.SessionDriver

  @type session_state :: InternalSession.t()
  @type runtime_context :: %{
          required(:agent_id) => String.t(),
          required(:session_id) => String.t(),
          optional(atom()) => term()
        }

  @typedoc """
  String-keyed handover result. `"status"` is `"handed_over"`, `"noop"`, or
  `"failed_hard"`; `"reason"` names the trigger or why nothing ran.
  """
  @type handover_result :: %{required(String.t()) => String.t()}

  @type mode :: :handover | :clear

  @default_ttl_ms 300_000
  @claude_ttl_ms 3_600_000
  @default_caps [{1_000_000, 300_000}]

  @doc """
  Start a new context generation now. `mode` is `:handover` (read back what
  the agent needs) or `:clear` (do not read earlier work back by default).
  """
  @spec handover(runtime_context(), String.t(), mode(), keyword()) ::
          {:ok, runtime_context(), handover_result()} | {:error, term()}
  def handover(context, session_id, mode \\ :handover, opts \\ [])

  def handover(%SalixStore.Agent.Owned{}, _session_id, _mode, _opts),
    do: {:error, :agent_lease_not_session_runtime_context}

  def handover(%{agent_id: agent_id} = context, session_id, mode, opts)
      when mode in [:handover, :clear] do
    with :ok <- require_session_context(context, session_id),
         do: InternalSessionFleet.compact_session(agent_id, session_id, mode, context, opts)
  end

  @doc """
  Hand over when a trigger holds, through the session's owner. The owner's
  own check runs in its session driver before every activation.
  """
  @spec maybe_handover(runtime_context(), String.t(), keyword()) ::
          {:ok, runtime_context(), handover_result()} | {:error, term()}
  def maybe_handover(context, session_id, opts \\ [])

  def maybe_handover(%SalixStore.Agent.Owned{}, _session_id, _opts),
    do: {:error, :agent_lease_not_session_runtime_context}

  def maybe_handover(%{agent_id: agent_id} = context, session_id, opts) do
    with :ok <- require_session_context(context, session_id),
         do:
           InternalSessionFleet.compact_session(
             agent_id,
             session_id,
             :maybe_compact,
             context,
             opts
           )
  end

  # ---- cache facts ----

  @doc """
  The host's facts for the kernel's handover policy (`CacheFacts`): the clock,
  the cache time to live, the reread cost estimate, the Group and Session
  settings, the window and its soft cap, and the request configuration.
  `extra` adds `cache_touch_ms` and `cache_touch_generation` of a confirmed
  keepalive and the `source_message_id` of an explicit request.
  """
  @spec facts(session_state() | nil, term(), map()) :: map()
  def facts(session, llm_opts, extra \\ %{}) do
    config = config()
    agent = agent_settings(llm_opts)
    window = context_window(llm_opts)
    tokens = if session, do: InternalSession.observed_prompt_tokens(session), else: 0
    model = llm_opt(llm_opts, :model)
    protocol = llm_opt(llm_opts, :protocol)

    %{
      "now_ms" => SystemsClock.system_time(:millisecond),
      "cache_ttl_ms" => ttl_ms(config, protocol, model),
      "reread_cost_micros" => reread_cost(text(model), tokens),
      "cold_threshold_micros" =>
        usd_micros(Map.get(agent, "cold_threshold_usd", config[:cold_threshold_usd])),
      "cold_override" => session_override(session),
      "cold_enabled" => Map.get(agent, "cold_cache", Keyword.get(config, :cold_cache, true)),
      "context_tokens" => window,
      "context_cap" => Map.get(agent, "context_cap") || cap_for(config, window),
      "profile_id" => text(llm_opt(llm_opts, :profile_id)),
      "model" => text(model),
      "protocol" => text(protocol)
    }
    |> Map.merge(extra)
  end

  @doc "The soft context cap for a window, or `nil`."
  @spec context_cap(term()) :: pos_integer() | nil
  def context_cap(llm_opts) do
    agent = agent_settings(llm_opts)
    Map.get(agent, "context_cap") || cap_for(config(), context_window(llm_opts))
  end

  @doc "The provider cache time to live of a model configuration."
  @spec cache_ttl_ms(term()) :: pos_integer()
  def cache_ttl_ms(llm_opts),
    do: ttl_ms(config(), llm_opt(llm_opts, :protocol), llm_opt(llm_opts, :model))

  defp config do
    case SystemsRuntime.get_env(:salix_agent, :handover, []) do
      config when is_list(config) -> config
      config when is_map(config) -> Map.to_list(config)
      _ -> []
    end
  end

  # An Agent control record may carry its own defaults in the model
  # configuration it resolves (`"handover"`).
  defp agent_settings(llm_opts) do
    case llm_opt(llm_opts, :handover) do
      %{} = settings -> Map.new(settings, fn {key, value} -> {to_string(key), value} end)
      _ -> %{}
    end
  end

  defp session_override(nil), do: nil

  defp session_override(session) do
    case InternalSession.get(session, :handover_cold_cache) do
      value when is_boolean(value) -> value
      _ -> nil
    end
  end

  defp ttl_ms(config, protocol, model) do
    ttls = Keyword.get(config, :cache_ttl_ms, %{})

    cond do
      # A catalog route names no protocol; its Claude models still run on
      # Anthropic.
      claude?(model) and text(protocol) in [nil, "anthropic"] ->
        Map.get(ttls, "anthropic_claude", @claude_ttl_ms)

      is_binary(text(protocol)) and is_integer(Map.get(ttls, text(protocol))) ->
        Map.get(ttls, text(protocol))

      true ->
        Map.get(ttls, "default", @default_ttl_ms)
    end
  end

  defp claude?(model) when is_binary(model) do
    model
    |> String.downcase()
    |> String.split("/")
    |> List.last()
    |> String.starts_with?("claude-")
  end

  defp claude?(_model), do: false

  # A cold reread: every prompt token at the uncached input price of the
  # catalog's reference price, long-context tiers included.
  defp reread_cost(model, tokens) when is_binary(model) and tokens > 0 do
    usage = %{
      "prompt_tokens" => tokens,
      "completion_tokens" => 0,
      "cache_read_input_tokens" => 0,
      "cache_write_input_tokens" => 0
    }

    case ModelReferencePrices.estimate(model, usage) do
      usd when is_number(usd) and usd >= 0 -> round(usd * 1_000_000)
      _ -> nil
    end
  end

  defp reread_cost(_model, _tokens), do: nil

  defp cap_for(config, window) do
    config
    |> Keyword.get(:context_cap, @default_caps)
    |> Enum.filter(fn {min_window, cap} ->
      is_integer(min_window) and is_integer(cap) and window >= min_window and cap < window
    end)
    |> Enum.map(&elem(&1, 1))
    |> Enum.min(fn -> nil end)
  end

  defp usd_micros(value) when is_integer(value) and value >= 0, do: value * 1_000_000
  defp usd_micros(value) when is_float(value) and value >= 0, do: round(value * 1_000_000)
  defp usd_micros(_value), do: nil

  defp text(value) when is_binary(value) and value != "", do: value

  defp text(value) when is_atom(value) and not is_nil(value) and not is_boolean(value),
    do: Atom.to_string(value)

  defp text(_value), do: nil

  # ---- the kernel's session driver ----

  @doc false
  # A handover's host: the runtime context, the session it read, and the
  # options its effects resolve along the way.
  def host(context, session, opts) do
    %{
      agent_id: context.agent_id,
      session_id: InternalSession.session_id(session),
      context: context,
      session: session,
      state: revision_state(context) || session,
      opts: opts
    }
  end

  @doc false
  # The driver event that starts an explicit handover or a check.
  def event(mode, opts, continuation) when mode in [:handover, :clear, :maybe_compact],
    do: {:compact, mode, explicit_facts(opts), continuation}

  @doc false
  # One handover effect. `{:answer, value, host, driver}` answers the driver;
  # `{:result, result}` is the handover's result for its continuation.
  def perform(host, driver, effect) do
    case effect do
      {:compaction_facts, _mode} ->
        llm_opts = resolve_llm_opts(host)
        {:answer, facts(host.state, llm_opts, keepalive_facts(host.opts)), host, driver}

      {:commit, events, opts, mode} ->
        commit(host, driver, events, opts, mode)

      {:compacted, result, _continuation} ->
        {:result, public_result(host, result)}
    end
  end

  # An explicit request decides without the model configuration: a person's
  # request wins over every other trigger.
  defp explicit_facts(opts) do
    %{"source_message_id" => opts[:result_source_message_id]}
    |> Map.merge(keepalive_facts(opts))
  end

  defp keepalive_facts(opts) do
    case opts[:cache_touch] do
      {at_ms, generation} when is_integer(at_ms) and is_integer(generation) ->
        %{"cache_touch_ms" => at_ms, "cache_touch_generation" => generation}

      _ ->
        %{}
    end
  end

  defp resolve_llm_opts(%{opts: opts, context: context, session: session}) do
    case Keyword.get(opts, :llm_opts) do
      nil ->
        case SalixAgent.LlmResolver.resolve_session(context.agent_id, session) do
          {:ok, llm} -> llm
          {:error, _reason} -> nil
        end

      resolved ->
        resolved
    end
  end

  defp commit(host, driver, events, opts, mode) do
    %{agent_id: agent_id, session_id: session_id, context: context} = host

    committed =
      SalixAgent.SubscriptionLog.context([agent_id: agent_id, session_id: session_id], fn ->
        SalixAgent.SubscriptionLog.span("handover_commit", [], fn ->
          SessionDriver.commit(
            agent_id,
            session_id,
            context[:revision],
            driver,
            {events, opts, mode}
          )
        end)
      end)

    case committed do
      {:ok, revision, driver} ->
        log_handover(host, events)
        {:answer, :ok, with_revision(host, revision), driver}

      {:rerouted, revision, driver, effect} ->
        {:rerouted, with_revision(host, revision), driver, effect}

      {:error, _} = error ->
        {:answer, error, host, driver}
    end
  end

  defp log_handover(host, events) do
    case Enum.find(events, &(&1["type"] == "handover")) do
      %{"handover" => preamble} ->
        CommaLog.log("session_handover", %{
          agent_id: host.agent_id,
          session_id: host.session_id,
          generation: preamble["generation"],
          reason: preamble["reason"],
          mode: preamble["mode"]
        })

      _ ->
        :ok
    end
  end

  defp with_revision(host, revision),
    do: %{host | context: Map.put(host.context, :revision, revision), state: revision.state}

  defp public_result(host, {:ok, result}), do: {:ok, host.context, result}
  defp public_result(_host, {:error, _} = error), do: error

  defp revision_state(%{revision: %Revision{state: state}}), do: state
  defp revision_state(_context), do: nil

  @doc """
  Settle an already acknowledged control handover that cannot run, binding
  the result to its source id. The public API polls for a result carrying that
  source id, so anything that declines an acknowledged control commits a
  result instead.
  """
  @spec commit_noop_result(String.t(), String.t(), String.t(), term()) ::
          {:ok, handover_result()} | {:error, term()}
  def commit_noop_result(agent_id, session_id, source_message_id, reason)
      when is_binary(agent_id) and is_binary(session_id) and is_binary(source_message_id),
      do: commit_settled_result(agent_id, session_id, "noop", reason, source_message_id)

  @doc false
  @spec commit_hard_failure_result(String.t(), String.t(), String.t(), term()) ::
          {:ok, handover_result()} | {:error, term()}
  def commit_hard_failure_result(agent_id, session_id, source_message_id, reason)
      when is_binary(agent_id) and is_binary(session_id) and is_binary(source_message_id),
      do: commit_settled_result(agent_id, session_id, "failed_hard", reason, source_message_id)

  defp commit_settled_result(agent_id, session_id, status, reason, source_message_id) do
    {result, events} =
      InternalSession.compaction_result_events(
        session_id,
        status,
        kernel_term(reason),
        source_message_id
      )

    case InternalSessionStore.commit(agent_id, session_id, events) do
      {:ok, _session} -> {:ok, result}
      {:error, _} = err -> err
    end
  end

  # Kernel terms carry data only. A process, reference, port, or function in
  # a failure reason crosses as its inspected text.
  defp kernel_term(value)
       when SystemsRuntime.Proc.is_process(value) or SystemsRuntime.Proc.is_ref(value) or
              is_port(value) or is_function(value),
       do: inspect(value)

  defp kernel_term(value) when is_list(value), do: kernel_list(value)

  defp kernel_term(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&kernel_term/1) |> List.to_tuple()

  defp kernel_term(value) when is_map(value),
    do:
      value
      |> :maps.to_list()
      |> Map.new(fn {key, item} -> {kernel_term(key), kernel_term(item)} end)

  defp kernel_term(value), do: value

  defp kernel_list([head | tail]), do: [kernel_term(head) | kernel_list(tail)]
  defp kernel_list([]), do: []
  defp kernel_list(tail), do: kernel_term(tail)

  defp require_session_context(%{session_id: session_id}, session_id)
       when is_binary(session_id),
       do: :ok

  defp require_session_context(%{session_id: actual}, expected),
    do: {:error, {:session_runtime_context_mismatch, expected, actual}}

  defp require_session_context(_context, session_id),
    do: {:error, {:session_runtime_context_missing, session_id}}

  # ---- reads ----

  @doc """
  The conversation to send the LLM: the handover preamble (or a legacy
  summary) followed by the messages after `compacted_through`.
  """
  @spec context(session_state()) :: [map()]
  def context(session) when InternalSession.is_session(session) do
    InternalSession.query(session, :provider_context)
  end

  @doc """
  The messages of `context/1` that `selector` selects, in order:
  `{:runtime_message_id, id}` or `{:tool_ids, ids}` for tool results by
  message id. The kernel does the per-message work for these messages only.
  """
  @spec context_where(session_state(), {:runtime_message_id, term()} | {:tool_ids, [term()]}) ::
          [map()]
  def context_where(session, selector) when InternalSession.is_session(session) do
    InternalSession.query(session, :provider_context_where, selector)
  end

  @doc """
  The context window the triggers measure against: the template's
  `context_tokens` when positive, else 128000.
  """
  @spec context_window(term()) :: pos_integer()
  def context_window(llm_opts),
    do:
      InternalSession.compaction_window(%{"context_tokens" => llm_opt(llm_opts, :context_tokens)})

  @doc "The diagnostic live-context token estimate."
  @spec context_tokens_used(session_state()) :: non_neg_integer()
  def context_tokens_used(session) when InternalSession.is_session(session),
    do: InternalSession.estimated_tokens(session)

  @doc "The handover reason the policy gives for these facts now, or `nil`."
  @spec pending_reason(session_state(), map()) :: String.t() | nil
  def pending_reason(session, facts) when InternalSession.is_session(session),
    do: InternalSession.query(session, :handover_reason, facts)

  # The window and model read the text key first.
  defp llm_opt(opts, key) when is_map(opts) and key in [:context_tokens, :model],
    do: opts[Atom.to_string(key)] || opts[key]

  defp llm_opt(opts, key) when is_map(opts), do: opts[key] || opts[Atom.to_string(key)]
  defp llm_opt(opts, key) when is_list(opts), do: Keyword.get(opts, key)
  defp llm_opt(_opts, _key), do: nil
end
