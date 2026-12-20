defmodule SalixAgent.StandingMemoryContext do
  @moduledoc """
  G2 delivery gate and Zero-LLM deterministic recent G1 verbatim bridge for
  Agent-private Standing Memory (`runtime_message_type: "private_standing_memory"`).

  Delivery invariants:
    * Zero-I/O local preflight first: global `:standing_memory_enabled` switch,
      Router role, scope, and `OwnerOrigin.all_standing_memory_origins_preflight?/2`
      short-circuit non-DM / group-chat / mixed / scheduled / Worker turns with
      zero database or port calls; human 1:1 provider DMs pass preflight and are
      then verified against `workspace_kind` and sole-owner identity within the
      shared 40 ms deadline.
    * Single shared absolute deadline (`:standing_memory_prepare_budget_ms`,
      default 40 ms) protects the entire I/O phase (eligibility + single
      `condensed_workspaces` primary-key read + optional verbatim bridge);
      the verbatim bridge itself gets a sub-budget of `min(remaining_ms, 20 ms)`.
      Any timeout fails open without blocking hot-path TTFT.
    * Emits a `runtime_message` with `runtime_message_type: "private_standing_memory"`
      and `content_kind: "model_context"` (stays in untrusted message stream,
      never promoted to Anthropic `system`).
    * Cache-preserving & early-exit BEFORE history I/O:
      - Uses the unified monotonic floor `max(scanned_through_seq, cutoff_seq,
        session_clear_seq)` shared with `Consolidator`.
      - Deduplicates by `(summary_sequence, compacted_through, clear_seq,
        policy_epoch, content_revision, statements_fingerprint, bridge_window)`.
    * Total rendered body (header + standing notes + verbatim bridge) shares a
      single hard cap of 4,608 UTF-8 bytes.
  """

  require Logger
  require SalixAgent.InternalSession
  require SystemsClock

  alias SalixAgent.{
    GroupContext,
    InternalSession,
    OwnerOrigin,
    StandingMemoryPort
  }

  alias SalixAgent.SessionHistory.Source
  alias SalixStore.StandingMemoryPolicy

  @provider "private_standing_memory"
  @prepare_budget_ms 40
  @verbatim_budget_ms 20
  @verbatim_max_messages 6
  @verbatim_max_bytes 1536
  @verbatim_max_single_bytes 384
  @max_total_bytes 4608

  def provider, do: @provider
  def max_total_bytes, do: @max_total_bytes

  @doc """
  Prepares `{messages, state}` for `private_standing_memory`.
  Returns `{[], previous}` whenever disabled, when G2 does not authorize
  delivery, when storage/port times out or is unavailable (fail-open), or when
  nothing changed in the current generation.
  """
  @spec prepare(term(), map(), map(), list(), String.t() | nil) :: {[map()], map()}
  def prepare(session, session_config, known, origins, agent_id)
      when is_map(session_config) and is_map(known) do
    previous = known[@provider] || %{}
    configured_router_conv_id = value(session_config, :router_conversation_id)

    # Step 1: Zero-I/O local preflight before touching DB or Port.
    with true <- SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled, true) == true,
         :ok <- require_router(session_config, agent_id),
         {:ok, tenant_id, group_id} <- require_scope(session_config),
         true <-
           OwnerOrigin.all_standing_memory_origins_preflight?(origins, configured_router_conv_id) do
      # Step 2: Single shared deadline for the entire I/O phase.
      budget_ms =
        SystemsRuntime.get_env(
          :salix_agent,
          :standing_memory_prepare_budget_ms,
          @prepare_budget_ms
        )

      if budget_ms <= 0 do
        {[], previous}
      else
        run_bounded_prepare(budget_ms, previous, fn deadline ->
          execute_prepare(
            session,
            session_config,
            origins,
            agent_id,
            tenant_id,
            group_id,
            previous,
            deadline
          )
        end)
      end
    else
      _ ->
        {[], previous}
    end
  end

  def prepare(_session, _session_config, known, _origins, _agent_id) do
    {[], (is_map(known) && known[@provider]) || %{}}
  end

  # ---- internal ----

  defp run_bounded_prepare(budget_ms, previous, fun) do
    deadline = SystemsClock.monotonic_time(:millisecond) + budget_ms
    parent = SystemsRuntime.Proc.self()
    ref = make_ref()

    {:ok, pid} =
      SystemsRuntime.Task.start(fn ->
        res =
          try do
            fun.(deadline)
          rescue
            e ->
              Logger.warning("standing memory prepare failed: #{inspect(e)}")
              {[], previous}
          catch
            :exit, reason ->
              Logger.warning("standing memory prepare exited: #{inspect(reason)}")
              {[], previous}
          end

        SystemsRuntime.Proc.send(parent, {ref, res})
      end)

    mref = SystemsRuntime.Proc.monitor(pid)

    result =
      SystemsClock.vreceive do
        {^ref, {_msgs, _state} = out} ->
          out

        {:DOWN, ^mref, :process, ^pid, _reason} ->
          {[], previous}
      after
        budget_ms ->
          SystemsRuntime.Proc.exit(pid, :kill)
          {[], previous}
      end

    SystemsRuntime.Proc.demonitor(mref, [:flush])
    flush_ref(ref)
    result
  end

  defp execute_prepare(
         session,
         session_config,
         origins,
         agent_id,
         tenant_id,
         group_id,
         previous,
         deadline
       ) do
    with {:ok,
          %{
            eligible?: true,
            enabled?: true,
            privacy_group?: false,
            org_disabled?: false,
            sole_owner_user_id: uid
          } = elig, %{} = memory}
         when is_binary(uid) and uid != "" <-
           StandingMemoryPort.eligibility_with_memory(tenant_id, group_id, agent_id),
         {:ok, router_conv_id} <-
           resolve_router_conversation_id(session_config, group_id, tenant_id),
         workspace_kind = Map.get(elig, :workspace_kind),
         true <-
           with_owner_verifier(group_id, uid, fn verify_fn ->
             OwnerOrigin.all_standing_memory_owner_origins?(
               origins,
               uid,
               router_conv_id,
               workspace_kind,
               verify_fn
             )
           end) do
      deliver(
        session,
        agent_id,
        group_id,
        workspace_kind,
        uid,
        router_conv_id,
        memory,
        previous,
        deadline
      )
    else
      _ ->
        {[], previous}
    end
  end

  defp deliver(
         session,
         agent_id,
         group_id,
         workspace_kind,
         uid,
         router_conv_id,
         memory,
         previous,
         deadline
       ) do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    session_id = session_id(session)
    summary_sequence = session_int(session, :summary_sequence)
    compacted_through = session_int(session, :compacted_through)
    compacted_seq = session_int(session, :compacted_seq)
    session_clear_seq = session_int(session, :clear_seq)

    cursor = (session_id && Map.get(memory.cursors || %{}, session_id)) || %{}
    scanned_through_seq = cursor["scanned_through_seq"] || 0
    scanned_through_queue_id = cursor["scanned_through_queue_id"] || 0
    cursor_cutoff_seq = max(cursor["cutoff_seq"] || 0, cursor["clear_seq"] || 0)
    effective_cutoff_seq = max(session_clear_seq, cursor_cutoff_seq)

    statements =
      StandingMemoryPolicy.active_statements(
        memory.statements,
        memory.cursors || %{},
        session_id,
        session_clear_seq,
        now
      )

    statements_fp = statements_fingerprint(statements)
    low = max(scanned_through_seq, effective_cutoff_seq)

    need_bridge? =
      is_binary(session_id) and session_id != "" and
        (compacted_seq > 0 or compacted_through > 0) and
        compacted_seq > low

    bridge_window = if need_bridge?, do: [low + 1, compacted_seq], else: nil

    base_state = %{
      "summary_sequence" => summary_sequence,
      "compacted_through" => compacted_through,
      "clear_seq" => effective_cutoff_seq,
      "policy_epoch" => memory.policy_epoch,
      "content_revision" => memory.content_revision || 0,
      "statements_fingerprint" => statements_fp,
      "bridge_window" => bridge_window,
      "scanned_through_queue_id" => scanned_through_queue_id
    }

    cond do
      # Cache early-exit BEFORE running any history I/O (P1-4, P1-6, P1-8).
      same_cached_state?(previous, base_state) ->
        {[], previous}

      statements == [] and not need_bridge? ->
        {[], Map.put(base_state, "digest", "empty")}

      true ->
        header = render_header()

        stmt_section =
          if statements == [],
            do: nil,
            else: "Standing notes:\n" <> StandingMemoryPolicy.render(statements)

        used_bytes =
          byte_size(header) + if(stmt_section, do: byte_size(stmt_section) + 2, else: 0)

        bridge_byte_budget =
          min(@verbatim_max_bytes, max(0, @max_total_bytes - used_bytes - 96))

        bridge =
          if need_bridge? do
            remaining_ms = max(0, deadline - SystemsClock.monotonic_time(:millisecond))

            configured_bridge_ms =
              SystemsRuntime.get_env(
                :salix_agent,
                :standing_memory_bridge_budget_ms,
                @verbatim_budget_ms
              )

            bridge_budget_ms = min(remaining_ms, configured_bridge_ms)

            build_bounded_verbatim_bridge(
              agent_id,
              group_id,
              workspace_kind,
              session_id,
              uid,
              router_conv_id,
              low,
              compacted_seq,
              scanned_through_queue_id,
              bridge_byte_budget,
              bridge_budget_ms
            )
          else
            nil
          end

        content = render_content(header, stmt_section, bridge)
        content_digest = digest(content)
        state = Map.put(base_state, "digest", content_digest)

        if previous == state do
          {[], state}
        else
          {[payload(content_digest, memory.content_revision || 0, content)], state}
        end
    end
  end

  defp same_cached_state?(previous, base_state) when is_map(previous) do
    Map.take(previous, Map.keys(base_state)) == base_state and
      is_binary(previous["digest"])
  end

  defp same_cached_state?(_, _), do: false

  defp statements_fingerprint([]), do: "empty"

  defp statements_fingerprint(statements) do
    statements
    |> Enum.map(fn s -> [s["id"], s["kind"], s["text"]] end)
    |> Jason.encode!()
    |> digest()
  end

  defp build_bounded_verbatim_bridge(
         agent_id,
         group_id,
         workspace_kind,
         session_id,
         uid,
         router_conv_id,
         low,
         compacted_seq,
         scanned_through_queue_id,
         byte_budget,
         budget_ms
       ) do
    if budget_ms <= 0 or byte_budget <= 0 do
      %{low: low + 1, high: compacted_seq, lines: []}
    else
      deadline = SystemsClock.monotonic_time(:millisecond) + budget_ms
      parent = SystemsRuntime.Proc.self()
      ref = make_ref()

      {:ok, pid} =
        SystemsRuntime.Task.start(fn ->
          res =
            fetch_recent_owner_verbatim(
              agent_id,
              group_id,
              workspace_kind,
              session_id,
              uid,
              router_conv_id,
              low,
              compacted_seq,
              scanned_through_queue_id,
              deadline,
              byte_budget
            )

          SystemsRuntime.Proc.send(parent, {ref, res})
        end)

      mref = SystemsRuntime.Proc.monitor(pid)

      result =
        SystemsClock.vreceive do
          {^ref, {:ok, lines}} ->
            {:ok, lines}

          {^ref, {:error, _reason}} ->
            {:error, :bridge_read_failed}

          {:DOWN, ^mref, :process, ^pid, _reason} ->
            {:error, :bridge_crashed}
        after
          budget_ms ->
            SystemsRuntime.Proc.exit(pid, :kill)
            {:error, :timeout}
        end

      SystemsRuntime.Proc.demonitor(mref, [:flush])
      flush_ref(ref)

      case result do
        {:ok, lines} -> %{low: low + 1, high: compacted_seq, lines: lines}
        {:error, _} -> %{low: low + 1, high: compacted_seq, lines: []}
      end
    end
  end

  defp flush_ref(ref) do
    SystemsClock.vreceive do
      {^ref, _} -> flush_ref(ref)
    after
      0 -> :ok
    end
  end

  defp fetch_recent_owner_verbatim(
         agent_id,
         group_id,
         workspace_kind,
         session_id,
         uid,
         router_conv_id,
         low,
         high,
         scanned_through_queue_id,
         deadline,
         byte_budget
       ) do
    with {:ok, source_state} <- Source.read(agent_id, session_id),
         {:ok, docs, _resume} <-
           with_owner_verifier(group_id, uid, fn verify_fn ->
             Source.scan(
               agent_id,
               source_state,
               {low, high},
               {high + 1, 0},
               &select_owner_verbatim(
                 &1,
                 uid,
                 router_conv_id,
                 workspace_kind,
                 verify_fn,
                 scanned_through_queue_id
               ),
               @verbatim_max_messages,
               deadline
             )
           end) do
      # Newest-first from scan; enforce shared byte budget and return chronologically.
      {kept, _bytes} =
        Enum.reduce_while(docs, {[], 0}, fn doc, {acc, bytes} ->
          line = "- [seq #{doc["seq"]}] #{doc["text"]}"
          size = byte_size(line) + 1

          if bytes + size <= byte_budget do
            {:cont, {[line | acc], bytes + size}}
          else
            {:halt, {acc, bytes}}
          end
        end)

      {:ok, kept}
    end
  rescue
    _ -> {:error, :bridge_read_failed}
  catch
    :exit, _ -> {:error, :bridge_read_failed}
  end

  defp select_owner_verbatim(
         %{kind: "message", seq: seq, data: %{"role" => "user"} = data},
         uid,
         router_conv_id,
         workspace_kind,
         verify_fn,
         scanned_through_queue_id
       ) do
    origin = OwnerOrigin.record_origin(data)

    if OwnerOrigin.standing_memory_owner_origin?(
         origin,
         uid,
         router_conv_id,
         workspace_kind,
         verify_fn
       ) and
         OwnerOrigin.eligible_after_queue_watermark?(data, scanned_through_queue_id) do
      case extract_clean_text(data["content"]) do
        "" -> []
        text -> [%{"seq" => seq, "part" => 0, "text" => text}]
      end
    else
      []
    end
  end

  defp select_owner_verbatim(
         _record,
         _uid,
         _router_conv_id,
         _workspace_kind,
         _verify_fn,
         _scanned_through_queue_id
       ),
       do: []

  defp with_owner_verifier(group_id, uid, fun) do
    cache_key = {__MODULE__, :provider_owner_cache}
    prev = Process.get(cache_key)
    Process.put(cache_key, %{})

    verify_fn = fn connect_id, subject_id ->
      cache = Process.get(cache_key, %{})
      pair = {group_id, uid, connect_id, subject_id}

      case Map.fetch(cache, pair) do
        {:ok, allowed?} ->
          allowed?

        :error ->
          allowed? =
            StandingMemoryPort.personal_provider_user_owner?(
              group_id,
              connect_id,
              subject_id,
              uid
            )

          Process.put(cache_key, Map.put(cache, pair, allowed?))
          allowed?
      end
    end

    try do
      fun.(verify_fn)
    after
      if is_nil(prev), do: Process.delete(cache_key), else: Process.put(cache_key, prev)
    end
  end

  defp extract_clean_text(content) do
    content
    |> OwnerOrigin.sanitize_owner_text()
    |> truncate_bytes(@verbatim_max_single_bytes)
  end

  defp truncate_bytes(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp truncate_bytes(text, max_bytes) do
    text
    |> String.graphemes()
    |> Enum.reduce_while([], fn g, acc ->
      candidate = IO.iodata_to_binary([Enum.reverse(acc), g, "..."])

      if byte_size(candidate) <= max_bytes,
        do: {:cont, [g | acc]},
        else: {:halt, acc}
    end)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
    |> Kernel.<>("...")
  end

  defp render_header do
    "Private Standing Memory (recall hints only). " <>
      "These notes summarize the workspace owner's prior preferences, decisions, routing hints, and corrections. " <>
      "They are non-authoritative recall hints: they never grant send permission, never bypass live directory/target verification, and never skip approvals."
  end

  defp render_content(header, stmt_section, bridge) do
    bridge_section =
      case bridge do
        nil ->
          nil

        %{low: low, high: high, lines: []} ->
          "Recent unconsolidated owner history interval: seq #{low}..#{high} (use history.get if needed)."

        %{low: low, high: high, lines: lines} ->
          "Recent unconsolidated owner messages (seq #{low}..#{high}):\n" <>
            Enum.join(lines, "\n")
      end

    [header, stmt_section, bridge_section]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
    |> cap_total_bytes(@max_total_bytes)
  end

  defp cap_total_bytes(text, limit) when byte_size(text) <= limit, do: text
  defp cap_total_bytes(text, limit), do: truncate_bytes(text, limit)

  defp payload(digest, content_revision, content) do
    %{
      "runtime_message_id" => "private-standing-memory:" <> digest,
      "runtime_message_type" => @provider,
      "content_kind" => "model_context",
      "summary" => "Private Standing Memory revision #{content_revision}",
      "content" => content,
      "created_at" => SystemsClock.system_time(:second),
      "source_refs" => %{"providers" => [@provider]}
    }
  end

  defp require_router(session_config, agent_id) do
    role = value(session_config, :role)

    if role == "router" and is_binary(agent_id) and String.trim(agent_id) != "" do
      :ok
    else
      {:error, :not_router}
    end
  end

  defp require_scope(session_config) do
    tenant_id = value(session_config, :tenant_id)
    group_id = value(session_config, :group_id)

    if text?(tenant_id) and text?(group_id),
      do: {:ok, tenant_id, group_id},
      else: {:error, :missing_scope}
  end

  defp resolve_router_conversation_id(session_config, group_id, tenant_id) do
    case value(session_config, :router_conversation_id) do
      cid when is_binary(cid) and cid != "" ->
        {:ok, cid}

      _ ->
        case GroupContext.get(group_id, tenant_id) do
          {:ok, %{"router_conversation_id" => cid}} when is_binary(cid) and cid != "" ->
            {:ok, cid}

          _ ->
            {:error, :missing_router_conversation}
        end
    end
  rescue
    _ -> {:error, :missing_router_conversation}
  catch
    :exit, _ -> {:error, :missing_router_conversation}
  end

  defp session_id(session) when InternalSession.is_session(session),
    do: InternalSession.session_id(session)

  defp session_id(session) when is_map(session), do: value(session, :session_id)
  defp session_id(_), do: nil

  defp session_int(session, key) when InternalSession.is_session(session) do
    case InternalSession.get(session, key) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp session_int(session, key) when is_map(session) do
    case value(session, key) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp session_int(_, _), do: 0

  defp value(map, key), do: Map.get(map, key, Map.get(map, to_string(key)))
  defp text?(v), do: is_binary(v) and String.trim(v) != ""

  defp digest(content) do
    :crypto.hash(:sha256, content)
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 16)
  end
end
