defmodule SalixAgent.StandingMemory.Consolidator do
  @moduledoc """
  Post-settlement async safe consolidator for Agent-private Standing Memory.

  Security & atomicity invariants:
    * Respects global kill-switch `:salix_agent, :standing_memory_enabled` (default `true`).
    * Re-verifies `StandingMemoryPort.eligibility/2` before any read/write;
      aborts immediately with zero writes if suspended, unbound, disabled,
      multi-owner, or a privacy group.
    * Uses the unified monotonic floor `max(scanned_through_seq, cutoff_seq,
      session_clear_seq)` shared with `StandingMemoryContext`.
    * Reads contiguous settled records `(scan_after, target_seq]` from
      `SessionHistory.Source`, bounded by `settled_through_seq` / durable
      `pending_target_seq`, never leaking unsettled next-turn inputs.
    * Commits ONLY the contiguous prefix actually scanned (`scanned_to_seq`),
      never skipping beyond `@max_pages`; when `scanned_to_seq < target_seq`,
      returns `{:ok, {:continue, memory, target_seq}}` (including after
      overflow cursor advances) so the scheduler resumes remaining backlog.
    * Strict G1 whitelist:
      1. Only human user messages passing `OwnerOrigin.standing_memory_owner_origin?/5`
         (internal Home-chat owner always; verified owner 1:1 provider DM in personal Workspaces).
      2. Only explicitly positive terminal-succeeded action summaries
         aggregated by `tool_call_id` (excluding `"running"` / `"async_running"`,
         failures, unknown/missing statuses, empty objects, and plain-text bodies).
    * Enforces the shared per-Group rate limit (12/h, 60/d) immediately before
      each real LLM extraction call (0-evidence/ineligible passes consume zero
      quota; CAS-conflict retries consume quota truthfully).
    * Requires every non-remove candidate operation to explicitly cite a valid
      `source_seq` or `source_seq_range` present in the read G1 owner messages
      (zero token-overlap guessing).
    * Commits atomically via single-transaction PG CAS (verifying
      `policy_epoch`, `revision`, `scanned_through_seq`, `cutoff_seq`, and live
      session `clear_seq`) with at most 1 retry.
  """

  require Logger

  alias SalixAgent.{
    AnalyzeLLM,
    GroupContext,
    LLM,
    OwnerOrigin,
    StandingMemoryPort
  }

  alias SalixAgent.SessionHistory.Source
  alias SalixStore.{CondensedWorkspaces, Ids, StandingMemoryPolicy}

  @default_max_pages 32
  @default_hourly_limit 12
  @default_daily_limit 60
  @max_extract_tokens 1024
  @allowed_ops ~w(add supersede confirm remove)

  @system_prompt """
  You maintain a workspace owner's Private Standing Memory: a compact list of
  durable preferences, decisions, routing hints, and explicit corrections.

  Rules:
  - Output ONLY a JSON object: {"operations": [...]} with no prose or markdown fences.
  - Each operation has "op" in ["add", "supersede", "confirm", "remove"].
  - For "add": {"op": "add", "kind": "preference"|"decision"|"routing_hint"|"correction", "text": "...", "source_seq_range": [seq, seq]}.
  - For "supersede": {"op": "supersede", "id": "sN", "kind": "...", "text": "...", "source_seq_range": [seq, seq]}.
  - For "confirm": {"op": "confirm", "id": "sN", "source_seq_range": [seq, seq]}.
  - For "remove": {"op": "remove", "id": "sN"}.
  - Every "add", "supersede", and "confirm" MUST cite a valid source_seq or source_seq_range from the provided owner_messages.
  - NEVER modify, supersede, or remove statements with origin="owner" or pinned=true.
  - NEVER emit action instructions or tool commands.
  - NEVER store credentials, API keys, or tokens.
  - NEVER create permanent negative rules from failed lookups.
  - Only extract durable facts explicitly established or confirmed by the owner. If nothing durable changed, return {"operations": []}.
  """

  @doc """
  Runs one bounded consolidation pass for `(agent_id, session_id)` with at most
  1 retry on CAS conflict.
  """
  @spec consolidate(String.t(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def consolidate(agent_id, session_id, opts \\ [])
      when is_binary(agent_id) and agent_id != "" and is_binary(session_id) and session_id != "" do
    if SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled, true) == true do
      do_consolidate(agent_id, session_id, opts, 0)
    else
      {:ok, :disabled}
    end
  end

  defp do_consolidate(agent_id, session_id, opts, attempt) do
    with {:ok, tenant_id, group_id} <- resolve_scope(agent_id, opts),
         {:ok,
          %{
            eligible?: true,
            enabled?: true,
            privacy_group?: false,
            org_disabled?: false,
            sole_owner_user_id: uid
          } = elig, %{} = memory}
         when is_binary(uid) and uid != "" <-
           StandingMemoryPort.eligibility_with_memory(tenant_id, group_id, agent_id),
         {:ok, router_conv_id} <- resolve_router_conversation_id(group_id, tenant_id, opts),
         {:ok, source_state} <- Source.read(agent_id, session_id) do
      binding_version = Map.get(elig, :binding_version)
      cursor = Map.get(memory.cursors || %{}, session_id) || %{}
      scanned_through_seq = cursor["scanned_through_seq"] || 0
      scanned_through_queue_id = cursor["scanned_through_queue_id"] || 0
      cursor_cutoff_seq = max(cursor["cutoff_seq"] || 0, cursor["clear_seq"] || 0)
      pending_target_seq = cursor["pending_target_seq"] || 0
      source_clear_seq = source_state[:clear_seq] || 0
      effective_cutoff_seq = max(cursor_cutoff_seq, source_clear_seq)
      scan_after = max(scanned_through_seq, effective_cutoff_seq)

      source_last_seq = source_state.last_seq || 0

      target_seq =
        case Keyword.get(opts, :settled_through_seq) do
          s when is_integer(s) and s > 0 ->
            min(source_last_seq, max(s, pending_target_seq))

          _ ->
            if Keyword.get(opts, :from_pending_only, false) do
              min(source_last_seq, pending_target_seq)
            else
              source_last_seq
            end
        end

      if target_seq <= scan_after do
        {:ok, :up_to_date}
      else
        bounded_state = %{source_state | last_seq: target_seq}

        case read_contiguous_records(agent_id, bounded_state, scan_after, target_seq) do
          {:ok, records, scanned_to_seq} ->
            evidence =
              extract_g1_evidence(records, uid, router_conv_id, scanned_through_queue_id,
                group_id: group_id,
                workspace_kind: Map.get(elig, :workspace_kind)
              )

            commit_opts =
              if is_integer(binding_version) and binding_version > 0,
                do: Keyword.put(opts, :expected_binding_version, binding_version),
                else: opts

            commit_evidence(
              group_id,
              agent_id,
              session_id,
              memory,
              scanned_through_seq,
              cursor_cutoff_seq,
              effective_cutoff_seq,
              scanned_to_seq,
              target_seq,
              evidence,
              commit_opts,
              attempt
            )

          {:error, reason} ->
            Logger.warning(
              "standing memory source read failed agent=#{agent_id} session=#{session_id} reason=#{inspect(reason)}"
            )

            {:error, reason}
        end
      end
    else
      {:ok, %{eligible?: false}, _} -> {:ok, :ineligible}
      {:ok, %{enabled?: false}, _} -> {:ok, :ineligible}
      {:ok, %{privacy_group?: true}, _} -> {:ok, :ineligible}
      {:ok, %{org_disabled?: true}, _} -> {:ok, :ineligible}
      {:error, :standing_memory_port_not_configured} -> {:error, :standing_memory_unavailable}
      {:error, :standing_memory_port_unavailable} -> {:error, :standing_memory_unavailable}
      {:error, :standing_memory_unavailable} -> {:error, :standing_memory_unavailable}
      {:error, :condensed_workspace_unavailable} -> {:error, :standing_memory_unavailable}
      {:error, :not_found} -> {:ok, :not_found}
      {:error, reason} -> {:error, reason}
      _ -> {:ok, :ineligible}
    end
  end

  defp commit_evidence(
         group_id,
         agent_id,
         session_id,
         memory,
         scanned_through_seq,
         cursor_cutoff_seq,
         effective_cutoff_seq,
         scanned_to_seq,
         target_seq,
         %{owner_messages: []} = _evidence,
         opts,
         attempt
       ) do
    # Zero G1 owner messages in this prefix -> advance cursor with 0 LLM calls and 0 rate-limit usage.
    cas_commit(
      group_id,
      agent_id,
      session_id,
      memory,
      scanned_through_seq,
      cursor_cutoff_seq,
      effective_cutoff_seq,
      scanned_to_seq,
      target_seq,
      [],
      opts,
      attempt
    )
  end

  defp commit_evidence(
         group_id,
         agent_id,
         session_id,
         memory,
         scanned_through_seq,
         cursor_cutoff_seq,
         effective_cutoff_seq,
         scanned_to_seq,
         target_seq,
         evidence,
         opts,
         attempt
       ) do
    if SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled, true) != true do
      {:ok, :disabled}
    else
      # Consume per-Group rate-limit quota immediately before each real extraction call,
      # verifying enabled status and policy_epoch under the same FOR UPDATE row lock.
      case check_group_rate(group_id, expected_policy_epoch: memory.policy_epoch) do
        :ok ->
          now = SystemsClock.timestamp(:utc_datetime_usec)

          active_statements =
            StandingMemoryPolicy.active_statements(
              memory.statements,
              memory.cursors || %{},
              session_id,
              effective_cutoff_seq,
              now
            )

          case extract_operations(agent_id, session_id, active_statements, evidence, opts) do
            {:ok, raw_ops} ->
              filtered_ops =
                sanitize_candidate_operations(raw_ops, active_statements, session_id, evidence)

              cas_commit(
                group_id,
                agent_id,
                session_id,
                memory,
                scanned_through_seq,
                cursor_cutoff_seq,
                effective_cutoff_seq,
                scanned_to_seq,
                target_seq,
                filtered_ops,
                opts,
                attempt
              )

            {:error, :billing_owner_missing} ->
              Logger.warning(
                "standing memory extraction skipped agent=#{agent_id} session=#{session_id} reason=billing_owner_missing"
              )

              {:ok, :ineligible}

            {:error, {:llm_error, {:billing_unavailable, _} = refusal}} = error ->
              # A billing denial (no credits, a model outside the plan) is
              # terminal for this pass: retrying cannot change it.
              if SalixAgent.BillingAvailability.denied?(refusal) do
                Logger.warning(
                  "standing memory extraction refused agent=#{agent_id} session=#{session_id}"
                )

                {:ok, :ineligible}
              else
                error
              end

            {:error, reason} ->
              Logger.warning(
                "standing memory extraction failed agent=#{agent_id} session=#{session_id} reason=#{inspect(reason)}"
              )

              {:error, reason}
          end

        {:rate_limited, retry_after_ms} ->
          {:ok, {:rate_limited, retry_after_ms, target_seq}}

        {:error, :standing_memory_disabled} ->
          {:ok, :ineligible}

        {:error, :cas_conflict} when attempt < 1 ->
          do_consolidate(agent_id, session_id, opts, attempt + 1)

        {:error, :cas_conflict} ->
          {:ok, :cas_conflict_deferred}
      end
    end
  end

  defp cas_commit(
         group_id,
         agent_id,
         session_id,
         memory,
         scanned_through_seq,
         cursor_cutoff_seq,
         effective_cutoff_seq,
         scanned_to_seq,
         target_seq,
         operations,
         opts,
         attempt,
         overflow_fallback? \\ false
       ) do
    if SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled, true) != true do
      {:ok, :disabled}
    else
      params = %{
        operations: operations,
        expected_revision: memory.revision,
        expected_scanned_seq: scanned_through_seq,
        expected_cutoff_seq: cursor_cutoff_seq,
        expected_policy_epoch: memory.policy_epoch,
        expected_binding_version: Keyword.get(opts, :expected_binding_version),
        scanned_through_seq: scanned_to_seq,
        clear_seq: effective_cutoff_seq
      }

      updated_by = %{
        "kind" => "consolidator",
        "agent_id" => agent_id,
        "session_id" => session_id
      }

      case CondensedWorkspaces.consolidate_standing_memory(
             group_id,
             agent_id,
             session_id,
             params,
             updated_by
           ) do
        {:ok, updated_memory, _evicted} ->
          cond do
            scanned_to_seq < target_seq ->
              {:ok, {:continue, updated_memory, target_seq}}

            overflow_fallback? ->
              {:ok, :overflow_skipped}

            true ->
              {:ok, updated_memory}
          end

        {:error, :cas_conflict} when attempt < 1 ->
          do_consolidate(agent_id, session_id, opts, attempt + 1)

        {:error, :cas_conflict} ->
          {:ok, :cas_conflict_deferred}

        {:error, {:overflow, _bytes, _limit, _current}} when not overflow_fallback? ->
          # Overflow rejects the batch; advance cursor for this prefix via the same
          # CAS + continuation path so backlog scanning never stalls or drops errors.
          cas_commit(
            group_id,
            agent_id,
            session_id,
            memory,
            scanned_through_seq,
            cursor_cutoff_seq,
            effective_cutoff_seq,
            scanned_to_seq,
            target_seq,
            [],
            opts,
            attempt,
            true
          )

        {:error, :standing_memory_disabled} ->
          {:ok, :ineligible}

        {:error, :workspace_binding_revoked} ->
          {:ok, :ineligible}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp check_group_rate(group_id, opts) do
    case CondensedWorkspaces.check_and_record_consolidator_run(
           group_id,
           hourly_limit(),
           daily_limit(),
           opts
         ) do
      :ok -> :ok
      {:rate_limited, retry_ms} -> {:rate_limited, retry_ms}
      {:error, :standing_memory_disabled} -> {:error, :standing_memory_disabled}
      {:error, :cas_conflict} -> {:error, :cas_conflict}
      {:error, _} -> {:rate_limited, 60_000}
    end
  end

  # ---- G1 contiguous source reading & strict whitelist filtering ----

  defp read_contiguous_records(agent_id, source_state, after_seq, target_seq) do
    max_pages =
      SystemsRuntime.get_env(:salix_agent, :standing_memory_max_pages, @default_max_pages)

    do_read_pages(agent_id, source_state, after_seq, target_seq, 0, max_pages, [])
  end

  defp do_read_pages(_agent_id, _source_state, after_seq, target_seq, _page_num, _max_pages, acc)
       when after_seq >= target_seq do
    {:ok, Enum.reverse(acc), after_seq}
  end

  defp do_read_pages(_agent_id, _source_state, after_seq, _target_seq, page_num, max_pages, acc)
       when page_num >= max_pages do
    {:ok, Enum.reverse(acc), after_seq}
  end

  defp do_read_pages(agent_id, source_state, after_seq, target_seq, page_num, max_pages, acc) do
    case Source.page(agent_id, source_state, after_seq) do
      {:ok, []} ->
        {:ok, Enum.reverse(acc), after_seq}

      {:ok, records} ->
        next_after = List.last(records).seq

        do_read_pages(
          agent_id,
          source_state,
          next_after,
          target_seq,
          page_num + 1,
          max_pages,
          Enum.reverse(records, acc)
        )

      {:error, :workspace_binding_revoked} ->
        {:ok, :ineligible}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  def extract_g1_evidence(records, uid, router_conv_id, scanned_through_queue_id \\ 0, opts \\ [])
      when is_list(records) do
    # Aggregate terminal status per tool_call_id in chronological order.
    # Only explicitly positive terminal success counts as `:ok`; unknown/missing
    # statuses, non-terminal `running`/`async_running`, empty maps, plain-text
    # bodies, and failures never produce `ok_actions`.
    terminal_statuses =
      Enum.reduce(records, %{}, fn record, acc ->
        case classify_tool_result(record) do
          {:ok, call_id} when is_binary(call_id) and call_id != "" ->
            Map.put(acc, call_id, :ok)

          {:terminal_failure, call_id} when is_binary(call_id) and call_id != "" ->
            Map.put(acc, call_id, :failed)

          {:non_terminal, call_id} when is_binary(call_id) and call_id != "" ->
            Map.put(acc, call_id, :running)

          {:unknown, call_id} when is_binary(call_id) and call_id != "" ->
            Map.put(acc, call_id, :unknown)

          _ ->
            acc
        end
      end)

    ok_call_ids =
      terminal_statuses
      |> Enum.filter(fn {_id, status} -> status == :ok end)
      |> MapSet.new(fn {id, _} -> id end)

    group_id = Keyword.get(opts, :group_id)
    workspace_kind = Keyword.get(opts, :workspace_kind)

    {owner_messages_rev, _cache} =
      Enum.reduce(records, {[], %{}}, fn
        %{kind: "message", seq: seq, data: %{"role" => "user"} = data}, {acc, cache} ->
          origin = OwnerOrigin.record_origin(data)

          {allowed?, next_cache} =
            verify_owner_origin(origin, uid, router_conv_id, group_id, workspace_kind, cache)

          if allowed? and
               OwnerOrigin.eligible_after_queue_watermark?(data, scanned_through_queue_id) do
            text = OwnerOrigin.sanitize_owner_text(data["content"])

            if text == "",
              do: {acc, next_cache},
              else: {[%{seq: seq, text: text} | acc], next_cache}
          else
            {acc, next_cache}
          end

        _, state ->
          state
      end)

    owner_messages = Enum.reverse(owner_messages_rev)

    ok_actions =
      records
      |> Enum.flat_map(fn
        %{kind: "message", seq: seq, data: %{"role" => "assistant", "tool_calls" => calls}}
        when is_list(calls) ->
          calls
          |> Enum.filter(fn call ->
            id = call["id"] || call[:id]
            is_binary(id) and MapSet.member?(ok_call_ids, id)
          end)
          |> Enum.map(fn call ->
            %{
              seq: seq,
              tool: call_tool_name(call),
              status: "ok"
            }
          end)
          |> Enum.reject(&(&1.tool == ""))

        _ ->
          []
      end)

    %{
      owner_messages: owner_messages,
      ok_actions: ok_actions
    }
  end

  defp verify_owner_origin(origin, uid, router_conv_id, group_id, workspace_kind, cache) do
    cache_ref = :erlang.make_ref()
    Process.put(cache_ref, cache)

    verify_fn = fn connect_id, subject_id ->
      cur = Process.get(cache_ref, %{})
      pair = {connect_id, subject_id}

      case Map.fetch(cur, pair) do
        {:ok, allowed?} ->
          allowed?

        :error ->
          allowed? =
            is_binary(group_id) and group_id != "" and
              StandingMemoryPort.personal_provider_user_owner?(
                group_id,
                connect_id,
                subject_id,
                uid
              )

          Process.put(cache_ref, Map.put(cur, pair, allowed?))
          allowed?
      end
    end

    try do
      allowed? =
        OwnerOrigin.standing_memory_owner_origin?(
          origin,
          uid,
          router_conv_id,
          workspace_kind,
          verify_fn
        )

      {allowed?, Process.get(cache_ref, cache)}
    after
      Process.delete(cache_ref)
    end
  end

  defp classify_tool_result(%{kind: "message", data: %{"role" => "tool"} = data}) do
    classify_result_map(data["tool_call_id"], data)
  end

  defp classify_tool_result(%{kind: kind, data: data})
       when kind in ["tool_result", "async_result"] and is_map(data) do
    classify_result_map(data["tool_call_id"] || data["call_id"], data)
  end

  defp classify_tool_result(_), do: :ignore

  defp classify_result_map(call_id, _data) when not is_binary(call_id) or call_id == "",
    do: :ignore

  defp classify_result_map(call_id, data) do
    status = normalize_status(data["status"])

    cond do
      # Explicit non-terminal / async running placeholders are NEVER success.
      status in ["running", "async_running", "pending", "in_progress"] ->
        {:non_terminal, call_id}

      # Explicit terminal failure metadata.
      data["is_error"] == true or data["error"] == true or
        (is_binary(data["error"]) and data["error"] != "") or is_map(data["error"]) or
        (is_binary(data["error_class"]) and data["error_class"] != "") or
        (is_binary(data["error_message"]) and data["error_message"] != "") or
        data["ok"] == false or
          status in ["error", "failed", "timeout", "crashed", "denied", "cancelled", "rejected"] ->
        {:terminal_failure, call_id}

      # Explicit positive terminal success metadata on the record itself.
      # If `status` is present and not a positive terminal value, even `ok: true` is rejected.
      status in ["ok", "completed", "succeeded", "success"] or
          (is_nil(status) and data["ok"] == true) ->
        {:ok, call_id}

      # Unknown non-nil top-level status is never treated as success (and clears prior :ok).
      not is_nil(status) ->
        {:unknown, call_id}

      # When top-level `status` and `ok` are absent, require an explicit positive
      # terminal status/ok in a structured JSON envelope (never default to :ok).
      true ->
        case structured_envelope_status(data["content"] || data["result_json"] || data["result"]) do
          :running -> {:non_terminal, call_id}
          :failed -> {:terminal_failure, call_id}
          :ok -> {:ok, call_id}
          :unknown -> {:unknown, call_id}
        end
    end
  end

  defp normalize_status(s) when is_atom(s) and not is_nil(s), do: Atom.to_string(s)
  defp normalize_status(s) when is_binary(s), do: String.downcase(String.trim(s))
  defp normalize_status(_), do: nil

  defp structured_envelope_status(raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = map} -> structured_envelope_status(map)
      _ -> :unknown
    end
  end

  defp structured_envelope_status(%{} = map) do
    status = normalize_status(map["status"])

    cond do
      status in ["running", "async_running", "pending", "in_progress"] ->
        :running

      map["ok"] == false ->
        :failed

      not is_nil(map["error"]) and map["error"] != false and map["error"] != "" ->
        :failed

      status in ["error", "failed", "denied", "timeout", "cancelled", "rejected"] ->
        :failed

      status in ["ok", "completed", "succeeded", "success"] or
          (is_nil(status) and map["ok"] == true) ->
        :ok

      true ->
        :unknown
    end
  end

  defp structured_envelope_status(_), do: :unknown

  defp call_tool_name(%{"name" => "call", "arguments" => %{"tool" => t}}) when is_binary(t), do: t
  defp call_tool_name(%{"name" => "call", "args" => %{"tool" => t}}) when is_binary(t), do: t
  defp call_tool_name(%{"function" => %{"name" => name}}) when is_binary(name), do: name
  defp call_tool_name(%{"name" => name}) when is_binary(name), do: name
  defp call_tool_name(_), do: ""

  # ---- Extraction & validation ----

  defp extract_operations(agent_id, session_id, existing_statements, evidence, opts) do
    extractor =
      Keyword.get(opts, :extractor_mod) ||
        SystemsRuntime.get_env(:salix_agent, :standing_memory_extractor_mod)

    if is_atom(extractor) and not is_nil(extractor) do
      extractor.extract(%{
        agent_id: agent_id,
        session_id: session_id,
        existing_statements: existing_statements,
        owner_messages: evidence.owner_messages,
        ok_actions: evidence.ok_actions
      })
    else
      extract_with_llm(agent_id, session_id, existing_statements, evidence)
    end
  end

  defp extract_with_llm(agent_id, session_id, existing_statements, evidence) do
    with {:ok, llm_opts} <- AnalyzeLLM.resolve(agent_id),
         {:ok, billing_context} <- extraction_billing_context(agent_id, session_id, llm_opts) do
      payload =
        Jason.encode!(%{
          "existing_statements" =>
            Enum.map(existing_statements, fn s ->
              Map.take(s, ~w(id text kind origin pinned))
            end),
          "owner_messages" => evidence.owner_messages,
          "ok_actions" => evidence.ok_actions
        })

      messages = [
        %{role: "system", content: @system_prompt},
        %{role: "user", content: payload}
      ]

      opts =
        llm_opts
        |> put_max_tokens(@max_extract_tokens)
        |> put_metering(billing_context)

      LLM.complete(messages, [], opts, agent_id: agent_id, session_id: session_id)
      |> unpack_llm_response()
    end
  end

  @doc false
  def unpack_llm_response({:final, text}) when is_binary(text), do: parse_extractor_json(text)

  def unpack_llm_response({:final, text, _trace_meta}) when is_binary(text),
    do: parse_extractor_json(text)

  def unpack_llm_response({:final, text, _provider_meta, _trace_meta}) when is_binary(text),
    do: parse_extractor_json(text)

  def unpack_llm_response({:assistant, text, []}) when is_binary(text),
    do: parse_extractor_json(text)

  def unpack_llm_response({:assistant, text, [], _meta}) when is_binary(text),
    do: parse_extractor_json(text)

  def unpack_llm_response({:assistant, text, [], _meta, _trace_meta}) when is_binary(text),
    do: parse_extractor_json(text)

  def unpack_llm_response({:assistant, _text, [_ | _]}),
    do: {:error, :unexpected_tool_calls}

  def unpack_llm_response({:assistant, _text, [_ | _], _meta}),
    do: {:error, :unexpected_tool_calls}

  def unpack_llm_response({:assistant, _text, [_ | _], _meta, _trace_meta}),
    do: {:error, :unexpected_tool_calls}

  def unpack_llm_response({:error, meta}), do: {:error, {:llm_error, meta}}
  def unpack_llm_response(other), do: {:error, {:unexpected_llm_response, other}}

  defp parse_extractor_json(text) do
    cleaned =
      text
      |> String.trim()
      |> String.replace(~r/\A```(?:json)?\s*/i, "")
      |> String.replace(~r/\s*```\z/, "")
      |> String.trim()

    case Jason.decode(cleaned) do
      {:ok, %{"operations" => ops}} when is_list(ops) -> {:ok, ops}
      {:ok, _other} -> {:error, :missing_operations_list}
      {:error, reason} -> {:error, {:invalid_json, reason}}
    end
  end

  defp sanitize_candidate_operations(raw_ops, existing_statements, session_id, evidence)
       when is_list(raw_ops) do
    protected_ids =
      existing_statements
      |> Enum.filter(&StandingMemoryPolicy.protected?/1)
      |> MapSet.new(& &1["id"])

    existing_ids = MapSet.new(existing_statements, & &1["id"])
    valid_seqs = MapSet.new(evidence.owner_messages, & &1.seq)

    raw_ops
    |> Enum.filter(&is_map/1)
    |> Enum.filter(&(&1["op"] in @allowed_ops))
    |> Enum.reject(fn op ->
      id = op["id"]

      op["op"] in ~w(supersede confirm remove) and
        (MapSet.member?(protected_ids, id) or not MapSet.member?(existing_ids, id))
    end)
    |> Enum.flat_map(fn op ->
      case resolve_source_seq_range(op, valid_seqs) do
        :invalid ->
          []

        range ->
          enriched =
            op
            |> Map.put("origin", "auto")
            |> Map.put("pinned", false)
            |> maybe_attach_source(session_id, range)

          case StandingMemoryPolicy.normalize_operations([enriched],
                 default_origin: "auto",
                 default_pinned: false
               ) do
            {:ok, [normalized]} -> [normalized]
            _ -> []
          end
      end
    end)
  end

  defp sanitize_candidate_operations(_raw_ops, _existing, _session_id, _evidence), do: []

  defp resolve_source_seq_range(%{"op" => "remove"}, _valid_seqs), do: nil

  defp resolve_source_seq_range(op, valid_seqs) do
    case op["source_seq_range"] do
      [from_seq, to_seq]
      when is_integer(from_seq) and is_integer(to_seq) and from_seq <= to_seq ->
        if MapSet.member?(valid_seqs, from_seq) and MapSet.member?(valid_seqs, to_seq) do
          [from_seq, to_seq]
        else
          :invalid
        end

      _ ->
        case op["source_seq"] do
          s when is_integer(s) ->
            if MapSet.member?(valid_seqs, s), do: [s, s], else: :invalid

          _ ->
            :invalid
        end
    end
  end

  defp maybe_attach_source(%{"op" => "remove"} = op, _session_id, _range),
    do: Map.take(op, ~w(op id))

  defp maybe_attach_source(%{"op" => "confirm"} = op, session_id, range) do
    op
    |> Map.take(~w(op id source_session_id source_seq_range expires_at))
    |> Map.put("source_session_id", session_id)
    |> Map.put("source_seq_range", range)
  end

  defp maybe_attach_source(op, session_id, range) do
    op
    |> Map.take(~w(op id text kind origin pinned source_session_id source_seq_range expires_at))
    |> Map.put("source_session_id", session_id)
    |> Map.put("source_seq_range", range)
  end

  defp resolve_scope(agent_id, opts) do
    group_id = Keyword.get(opts, :group_id) || safe_group_id(agent_id)
    tenant_id = Keyword.get(opts, :tenant_id) || (group_id && safe_tenant_id(group_id))

    if is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
      {:ok, tenant_id, group_id}
    else
      {:error, :missing_scope}
    end
  end

  defp safe_group_id(agent_id) do
    Ids.group_id_from_agent!(agent_id)
  rescue
    _ -> nil
  end

  defp safe_tenant_id(group_id) do
    Ids.tenant_id_from_group!(group_id)
  rescue
    _ -> nil
  end

  defp resolve_router_conversation_id(group_id, tenant_id, opts) do
    case Keyword.get(opts, :router_conversation_id) do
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
  end

  # The extraction is system work billed to the session's owner, like title
  # generation (docs/billing-models.md#hosted-model-allowance). The account
  # comes from the session's billing context, set by the server, or else from
  # the Group's billing owner. A platform call without one is never sent: an
  # empty account would skip the hosted model check and the fee check. A call
  # on the Tenant's own credentials needs no account.
  defp extraction_billing_context(agent_id, session_id, llm_opts) do
    session =
      case session_billing_context(agent_id, session_id) do
        {:ok, context} -> context
        {:error, _} -> %{}
      end

    if billing_account?(session) do
      {:ok, session}
    else
      case group_billing_owner(agent_id) do
        %{} = owner ->
          {:ok, owner}

        nil ->
          if SalixAgent.LLMMetering.tenant_funded_route?(llm_opts),
            do: {:ok, session},
            else: {:error, :billing_owner_missing}
      end
    end
  end

  defp group_billing_owner(agent_id) do
    group_id = Ids.group_id_from_agent!(agent_id)
    tenant_id = Ids.tenant_id_from_group!(group_id)

    case GroupContext.get(group_id, tenant_id) do
      {:ok, %{"billing_owner" => %{} = owner}} -> if billing_account?(owner), do: owner
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp billing_account?(%{} = context) do
    case context["billing_account_id"] || context[:billing_account_id] do
      id when is_binary(id) -> String.trim(id) != ""
      _ -> false
    end
  end

  defp session_billing_context(agent_id, session_id) do
    case SalixAgent.InternalSessionStore.with_session(agent_id, session_id, fn session ->
           {:ok, SalixAgent.InternalSession.get(session, :billing_context) || %{}}
         end) do
      {:ok, billing_context} when is_map(billing_context) -> {:ok, billing_context}
      _ -> {:error, :billing_context_unavailable}
    end
  rescue
    _ -> {:error, :billing_context_unavailable}
  catch
    :exit, _ -> {:error, :billing_context_unavailable}
  end

  defp put_metering(opts, billing_context) when is_map(opts) do
    opts
    |> Map.put("billing_context", billing_context)
    |> Map.put("entrypoint", "standing_memory")
    |> Map.put("actor_type", "system")
  end

  defp put_metering(opts, billing_context) when is_list(opts) do
    opts
    |> Keyword.put(:billing_context, billing_context)
    |> Keyword.put(:entrypoint, "standing_memory")
    |> Keyword.put(:actor_type, "system")
  end

  defp put_max_tokens(opts, max_tokens) when is_map(opts),
    do: Map.put(opts, "max_tokens", max_tokens)

  defp put_max_tokens(opts, max_tokens) when is_list(opts),
    do: Keyword.put(opts, :max_tokens, max_tokens)

  defp put_max_tokens(_opts, max_tokens), do: [max_tokens: max_tokens]

  defp hourly_limit,
    do: SystemsRuntime.get_env(:salix_agent, :standing_memory_hourly_limit, @default_hourly_limit)

  defp daily_limit,
    do: SystemsRuntime.get_env(:salix_agent, :standing_memory_daily_limit, @default_daily_limit)
end
