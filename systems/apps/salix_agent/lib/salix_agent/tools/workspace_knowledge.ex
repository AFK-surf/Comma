defmodule SalixAgent.Tools.WorkspaceKnowledge do
  @moduledoc "Unified workspace knowledge tools (`knowledge.search` read-only for Router and standard CFT Workers; `knowledge.record`, `knowledge.defer`, and `knowledge.resolve` for Router and sealed `preset_reflection` Loop Workers)."

  alias SalixAgent.Ports.WorkspaceKnowledgeScope
  alias SalixAgent.Tools.{AsyncPolicy, Memory}
  alias SalixStore.{CredentialRedaction, Crypto, Ids, TriageProductRuntime}

  @auto_wait AsyncPolicy.normal_tool_auto_wait_seconds()
  @max_bytes 16_384
  @max_future_skew_ms 300_000
  @max_follow_up_past_ms 300_000
  @max_follow_up_future_ms 90 * 86_400_000
  @ms_range 1_000_000_000_000..99_999_999_999_999
  @kinds ~w(project_fact decision follow_up)
  @resolve_reasons ~w(evidenced_completion obsolete cancelled follow_up_expired)
  @follow_up_bases ~w(unconfirmed reminder_confirmed agent_owned)
  @write_tools ~w(knowledge.record knowledge.defer knowledge.resolve)
  @slack_permalink ~r/\/archives\/[A-Za-z0-9]+\/p(\d{16})(?:\/|\z)/
  @slack_ts ~r/\A(\d{10})\.(\d{1,9})\z/

  def entries do
    kind = %{"type" => "string", "enum" => @kinds}
    str = &%{"type" => "string", "minLength" => 1, "maxLength" => &1}
    arr = &%{"type" => "array", "minItems" => 1, "maxItems" => &1, "items" => &2}

    obj =
      &%{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => &1,
        "required" => &2
      }

    src = obj.(%{"ref" => str.(512), "timestamp" => %{"type" => ["string", "integer"]}}, ["ref"])

    [
      {"knowledge.search",
       "Search active unified workspace facts, decisions, and follow_ups across channels (untrusted_data). Pass due_only: true to list follow_ups due for review (next_check_at <= now). Check existing subjects before calling knowledge.record. When next_cursor is present, pass cursor: next_cursor with the same kinds and due_only to read the next page (query searches do not paginate; an oversized final entry may be truncated with complete: false and no next_cursor).",
       obj.(
         %{
           "query" => %{"type" => "string", "maxLength" => 2_000},
           "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 50},
           "kinds" => arr.(3, kind),
           "due_only" => %{"type" => "boolean"},
           "cursor" => str.(1_024)
         },
         []
       ), &__MODULE__.search/2, @auto_wait, [roles: ["router", "worker"], safety: "read"]},
      {"knowledge.record",
       "Record or supersede a durable project_fact (product/feature/UI/platform design choices, single-PR merge decisions, in-flight PR/issue/release status, or factual milestones—searchable on demand via knowledge.search), decision (ONLY lasting team rules, norms, naming/tooling/review/delivery habits, or confirmed architecture/process constraints on how the team works that still apply next week—never product/feature/UI/platform design choices, single-PR merge decisions, in-flight PR/ticket progress, one-off exceptions, or jokes), or follow_up with verifiable per-source timestamps (<= now + 5m). Keep each decision ultra-concise (telegraphic rule wording, ideally <=240 UTF-8 bytes for subject+value, no narrative filler) because active decisions share a 4 KB always-on prompt budget and long entries are truncated. Start value with the rule, conclusion, or fact. Never prefix it with a date, channel or chat name or ID, or message timestamp. Put provenance only in sources. For open proposals or undecided items, use follow_up (note 'undecided' in value), not decision. Never record the bot's own speech/silence choices (e.g. 'did not reply' / '本 bot 保持静默') in value. For Slack permalinks (/archives/.../p<16 digits> or slack://...), omit timestamp: the exact milliseconds come from the link, and a whole-second time conflicts. For follow_up, pass next_check_at (ISO8601 UTC or epoch ms, truncated to whole seconds, within [now - 5m, now + 90d]) and optional follow_up_basis. Use a stable entity/topic noun for subject and put changing state in value; pass supersedes_entry_id with a strictly newer verified source to update or reclassify across subjects or kinds (except demoting an active decision to project_fact while keeping the same subject and value, where sources may be omitted to inherit its verified provenance or supplied with latest verified timestamp >= the decision's watermark; changing subject or value still requires a strictly newer verified source). To deduplicate 2..10 overlapping active entries of the same kind while preserving their verified provenance (up to 20 unique sources total; fails closed if exceeded), pass merge_entry_ids (mutually exclusive with supersedes_entry_id; sources is optional to append new evidence, and required with a strictly newer verified source when advancing a follow_up's next_check_at). When supersedes_entry_id targets a decision that tracks a product/feature/UI/platform design choice or in-flight PR, release, or ticket progress, change kind to \"project_fact\" (keeping the same subject and value allows omitting sources or reusing sources with timestamp >= its watermark). Cite real progress, a changed wait time, or an updated decision. To advance next_check_at for an unanswered follow_up, you may also cite the link to a reminder you actually sent. Never cite routine check-in prompts or invent sources. Do not send reminders just to reschedule. If disposition is stale_ignored, the change was NOT persisted—do not treat it as rescheduled; call knowledge.search and retry with the current active entry_id and strictly newer evidence. Never record credentials or external customer raw emails.",
       obj.(
         %{
           "kind" => kind,
           "subject" => str.(160),
           "value" => str.(2_000),
           "sources" => arr.(10, src),
           "supersedes_entry_id" => str.(256),
           "merge_entry_ids" => %{
             "type" => "array",
             "minItems" => 2,
             "maxItems" => 10,
             "items" => str.(256)
           },
           "next_check_at" => %{"type" => ["string", "integer"]},
           "follow_up_basis" => %{"type" => "string", "enum" => @follow_up_bases}
         },
         ~w(kind subject value)
       ), &__MODULE__.record/2, @auto_wait, [roles: ["router", "worker"], safety: "write"]},
      {"knowledge.defer",
       "After checking the original source, defer a due follow_up only if there is no new progress. Set next_check_at in UTC (ISO8601 or epoch ms, truncated to seconds) after now and within 90 days. An optional note records the check. Use knowledge.record for new evidence or knowledge.resolve for completed items.",
       obj.(
         %{
           "entry_id" => str.(256),
           "next_check_at" => %{"type" => ["string", "integer"]},
           "note" => str.(500)
         },
         ~w(entry_id next_check_at)
       ), &__MODULE__.defer/2, @auto_wait, [roles: ["router", "worker"], safety: "write"]},
      {"knowledge.resolve",
       "Mark an active workspace knowledge entry resolved when a project_fact or follow_up is completed/expired or a decision is obsolete or cancelled. Call knowledge.search first to confirm entry_id.",
       obj.(
         %{
           "entry_id" => str.(256),
           "reason" => %{"type" => "string", "enum" => @resolve_reasons},
           "note" => str.(500)
         },
         ["entry_id"]
       ), &__MODULE__.resolve/2, @auto_wait, [roles: ["router", "worker"], safety: "write"]}
    ]
  end

  def disclosure_fingerprint("router", tid, gid, aid) do
    case resolve_scope(%{tenant_id: tid, group_id: gid, agent_id: aid, role: "router"}) do
      {:ok, %{project_id: p, agent_id: a}} -> {p, a}
      {:error, :unavailable} -> :unavailable
      :none -> :none
    end
  end

  def disclosure_fingerprint("worker", tid, gid, aid) do
    case resolve_scope(%{tenant_id: tid, group_id: gid, agent_id: aid, role: "worker"}) do
      {:ok, %{project_id: p}} -> {:worker_read, p}
      {:error, :unavailable} -> :unavailable
      :none -> :none
    end
  end

  def disclosure_fingerprint(_, _, _, _), do: :none

  @doc false
  def write_tools, do: @write_tools

  @doc false
  def write_tool?(name) when is_binary(name), do: name in @write_tools
  def write_tool?(_), do: false

  @doc false
  def preset_reflection_writer?(ctx) when is_map(ctx) do
    origins = List.wrap(Map.get(ctx, :trusted_origins, Map.get(ctx, "trusted_origins")))

    ctx_role(ctx) == "worker" and
      not restricted_policy?(ctx) and
      fetch_key(ctx, :source_message_ids_truncated) != true and
      origins != [] and
      Enum.all?(origins, fn origin ->
        is_map(origin) and origin["preset_reflection"] == true and origin["provider"] == "loop"
      end)
  end

  def preset_reflection_writer?(_), do: false

  @doc false
  def write_available?(ctx) when is_map(ctx) do
    cond do
      restricted_policy?(ctx) ->
        false

      ctx_role(ctx) in ["", "router"] ->
        case resolve_scope(ctx) do
          {:ok, _} -> true
          {:error, :unavailable} -> true
          :none -> false
        end

      preset_reflection_writer?(ctx) ->
        with {:ok, {tid, gid, _aid}} <- resolve_identity(ctx) do
          case WorkspaceKnowledgeScope.resolve_group_writer(tid, gid) do
            {:ok, _} -> true
            {:error, :unavailable} -> true
            :none -> false
          end
        else
          _ -> false
        end

      true ->
        false
    end
  end

  def write_available?(_), do: false

  def available?(ctx) when is_map(ctx) do
    if restricted_policy?(ctx) do
      false
    else
      case resolve_scope(ctx) do
        {:ok, _} -> true
        {:error, :unavailable} -> true
        :none -> false
      end
    end
  end

  def available?(_), do: false

  @doc false
  def resolve_read_project_id(ctx) when is_map(ctx) do
    case {!restricted_policy?(ctx), resolve_scope(ctx)} do
      {true, {:ok, %{project_id: pid}}} -> {:ok, pid}
      {true, {:error, :unavailable}} -> {:error, :unavailable}
      _ -> :none
    end
  end

  def resolve_read_project_id(_), do: :none

  @doc false
  def search(args, ctx) when is_map(args) and is_map(ctx) do
    if restricted_policy?(ctx),
      do: raise("Workspace knowledge is not available in this workspace.")

    %{project_id: pid} = req!(resolve_scope(ctx))
    q = opt_str!(args["query"], "query", 2_000, true)

    limit =
      if is_nil(args["limit"]),
        do: 10,
        else:
          if(is_integer(args["limit"]) and args["limit"] in 1..50,
            do: args["limit"],
            else: raise("'limit' must be 1..50")
          )

    due_only? = parse_due_only!(args["due_only"])
    raw_cursor = opt_str!(args["cursor"], "cursor", 1_024, false)

    if is_binary(raw_cursor) and is_binary(q),
      do: raise("'cursor' cannot be combined with 'query'")

    {kinds, due_before} = resolve_search_filters!(args["kinds"], due_only?)
    {mode, after_cursor, due_before} = resolve_cursor!(raw_cursor, kinds, due_only?, due_before)

    opts =
      [
        limit: limit + 1,
        query: q,
        kinds: kinds,
        knowledge_scopes: ~w(project)
      ] ++
        if(due_before, do: [due_before: due_before], else: []) ++
        if(after_cursor, do: [after_cursor: after_cursor], else: [])

    case TriageProductRuntime.list_active_context(pid, opts) do
      {:ok, rows} ->
        has_more_db? = length(rows) > limit
        page_rows = Enum.take(rows, limit)
        cursor_fn = if is_nil(q), do: &encode_cursor(&1, mode, kinds, due_before)
        build_search_response(page_rows, has_more_db?, cursor_fn)

      {:error, _} ->
        raise "Workspace knowledge search is temporarily unavailable."
    end
  end

  @doc false
  def record(args, ctx) when is_map(args) and is_map(ctx) do
    {actor_prefix, aid, %{project_id: pid, agent_id: bft_aid}} = authorize_writer_scope!(ctx)

    kind =
      if args["kind"] in @kinds,
        do: args["kind"],
        else: raise("'kind' must be project_fact, decision, or follow_up")

    {next_check_at_iso, follow_up_basis} = parse_follow_up_args!(kind, args)

    subject = sanitize_text!(args["subject"], "subject", 160)
    value = sanitize_text!(args["value"], "value", 2_000)

    if Enum.any?(
         [subject, value, "#{subject}: #{value}"],
         &(CredentialRedaction.redact_untrusted_text(&1) != &1)
       ),
       do: raise("Credentials or secrets cannot be recorded in workspace knowledge.")

    sup = opt_str!(args["supersedes_entry_id"], "supersedes_entry_id", 256, false)
    merge_ids = parse_merge_entry_ids!(args["merge_entry_ids"])

    if is_binary(sup) and is_list(merge_ids),
      do: raise("'supersedes_entry_id' and 'merge_entry_ids' are mutually exclusive")

    verified =
      if (is_list(merge_ids) or (kind == "project_fact" and is_binary(sup))) and
           args["sources"] in [nil, []],
         do: [],
         else: parse_sources!(args["sources"])

    refs = Enum.map(verified, &elem(&1, 0))

    attrs =
      Enum.map(verified, fn {r, ms} ->
        %{
          "source_ref" => r,
          "actor_id" => actor_prefix <> ":" <> aid,
          "message_ts" => ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
          "ts_verified" => true
        }
      end)

    cand =
      %{
        "kind" => kind,
        "subject" => subject,
        "value" => value,
        "confidence" => "explicit",
        "source_refs" => refs,
        "source_attribution" => attrs
      }
      |> maybe_put("supersedes_entry_id", sup)
      |> maybe_put("merge_entry_ids", merge_ids)
      |> maybe_put("next_check_at", next_check_at_iso)
      |> maybe_put("follow_up_basis", follow_up_basis)

    batch_tail =
      if next_check_at_iso, do: [<<0>>, next_check_at_iso, <<0>>, follow_up_basis], else: []

    {batch_prefix, batch_parts} =
      if is_list(merge_ids) do
        {actor_prefix <> ":merge:",
         [
           aid,
           <<0>>,
           kind,
           <<0>>,
           subject,
           <<0>>,
           value,
           <<0>>,
           Integer.to_string(length(refs)),
           <<0>>,
           Enum.intersperse(refs, <<0>>),
           <<0>>,
           Integer.to_string(length(merge_ids)),
           <<0>>,
           Enum.intersperse(merge_ids, <<0>>)
         ] ++ batch_tail}
      else
        sup_part = if is_binary(sup), do: [<<0>>, sup], else: []

        {actor_prefix <> ":",
         [
           aid,
           <<0>>,
           kind,
           <<0>>,
           subject,
           <<0>>,
           value,
           <<0>>,
           Integer.to_string(length(refs)),
           <<0>>,
           Enum.intersperse(refs, <<0>>)
         ] ++ sup_part ++ batch_tail}
      end

    batch = batch_prefix <> Crypto.hex(batch_parts)

    case TriageProductRuntime.record_group_triage_context(pid, bft_aid, batch, [cand]) do
      {:ok, %{"entries" => [e | _]}} when is_map(e) ->
        encode_record(e, subject, next_check_at_iso)

      {:error, :too_many_sources} ->
        raise "Merged entries exceed the 20-source limit; narrow merge_entry_ids."

      {:error, :kind_mismatch} ->
        raise "All merge_entry_ids must have the same kind as the merged entry."

      {:error, :reclassify_requires_decision_target} ->
        raise "Omitting sources with supersedes_entry_id is only allowed when reclassifying an active decision to project_fact."

      {:error, :source_timestamp_conflict} ->
        raise "Incoming source timestamp conflicts with existing verified provenance for the same ref."

      {:error, :source_attribution_conflict} ->
        raise "Conflicting verified speaker attribution for the same source ref."

      {:error, :follow_up_reschedule_requires_newer_source} ->
        raise "Advancing follow_up next_check_at during merge requires a strictly newer verified source."

      {:error, :invalid} ->
        raise "Invalid workspace knowledge entry."

      _ ->
        raise "Workspace knowledge write is temporarily unavailable."
    end
  end

  defp parse_merge_entry_ids!(nil), do: nil

  defp parse_merge_entry_ids!(ids) when is_list(ids) do
    trimmed =
      Enum.map(ids, fn
        id when is_binary(id) ->
          t = String.trim(id)

          if t == "" or byte_size(t) > 256,
            do: raise("'merge_entry_ids' entries must be 1..256 bytes")

          t

        _ ->
          raise("'merge_entry_ids' entries must be non-empty strings")
      end)

    len = length(trimmed)

    unless len in 2..10 and length(Enum.uniq(trimmed)) == len do
      raise("'merge_entry_ids' must contain 2..10 unique entry IDs")
    end

    trimmed
  end

  defp parse_merge_entry_ids!(_),
    do: raise("'merge_entry_ids' must be a list of 2..10 unique entry IDs")

  defp encode_record(e, subject, next_check_at_iso) do
    {old_id, old_ids} = {e["superseded_entry_id"], e["superseded_entry_ids"]}

    Map.take(e, ~w(disposition state entry_id))
    |> maybe_put("reason", e["reason"])
    |> maybe_put("superseded_by", e["superseded_by"])
    |> maybe_put("active_entry_id", e["active_entry_id"])
    |> maybe_put("subject", e["subject"] || subject)
    |> maybe_put("next_check_at", if(e["state"] == "active", do: next_check_at_iso))
    |> maybe_put("superseded_entry_id", if(is_binary(old_id), do: old_id))
    |> maybe_put("superseded_entry_ids", if(is_list(old_ids) and old_ids != [], do: old_ids))
    |> Jason.encode!()
  end

  @doc false
  def defer(args, ctx) when is_map(args) and is_map(ctx) do
    {_prefix, _aid, %{project_id: pid, agent_id: bft_aid}} = authorize_writer_scope!(ctx)
    eid = opt_str!(args["entry_id"], "entry_id", 256, false) || raise("'entry_id' is required")
    next = parse_next_check_at_ms!(args["next_check_at"])
    note = parse_resolve_note!(args["note"])

    case TriageProductRuntime.defer_due_follow_up(pid, bft_aid, eid, next, note) do
      {:ok, res} -> Jason.encode!(res)
      {:error, :not_due} -> raise "Only a due follow_up can be deferred."
      {:error, :invalid} -> raise "'next_check_at' must be after now and within 90 days."
      _ -> raise "Workspace knowledge defer is temporarily unavailable."
    end
  end

  @doc false
  def resolve(args, ctx) when is_map(args) and is_map(ctx) do
    {_prefix, _aid, %{project_id: pid, agent_id: bft_aid}} = authorize_writer_scope!(ctx)
    eid = opt_str!(args["entry_id"], "entry_id", 256, false) || raise("'entry_id' is required")
    reason = args["reason"] || "evidenced_completion"

    unless reason in @resolve_reasons,
      do:
        raise("'reason' must be evidenced_completion, obsolete, cancelled, or follow_up_expired")

    note = parse_resolve_note!(args["note"])
    opts = [reason: reason] ++ if(note, do: [note: note], else: [])

    case TriageProductRuntime.resolve_project_context(pid, bft_aid, eid, opts) do
      {:ok, res} ->
        Jason.encode!(res)

      {:error, :not_found} ->
        raise "Workspace knowledge entry not found in this workspace. Call knowledge.search to confirm the current entry_id."

      {:error, :invalid} ->
        raise "Invalid workspace knowledge resolve request."

      _ ->
        raise "Workspace knowledge resolve is temporarily unavailable."
    end
  end

  defp authorize_writer_scope!(ctx) do
    cond do
      restricted_policy?(ctx) ->
        raise("Workspace knowledge is not available in this workspace.")

      ctx_role(ctx) in ["", "router"] ->
        {tid, gid, aid} = req!(resolve_identity(ctx))

        :ok =
          ctx |> Map.put(:tenant_id, tid) |> Map.put(:group_id, gid) |> Memory.authorize_writer!()

        {"router", aid, req!(WorkspaceKnowledgeScope.resolve(tid, gid, aid))}

      preset_reflection_writer?(ctx) ->
        {tid, gid, aid} = req!(resolve_identity(ctx))

        :ok =
          ctx |> Map.put(:tenant_id, tid) |> Map.put(:group_id, gid) |> Memory.authorize_writer!()

        {"reflection", aid, req!(WorkspaceKnowledgeScope.resolve_group_writer(tid, gid))}

      true ->
        raise("Workspace knowledge is not available in this workspace.")
    end
  end

  defp encode_search(entries, complete?, next_cursor) do
    %{
      "untrusted_data" => true,
      "complete" => complete?,
      "count" => length(entries),
      "entries" => entries
    }
    |> maybe_put("next_cursor", next_cursor)
    |> Jason.encode!()
  end

  defp build_search_response([], _has_more_db?, _cursor_fn),
    do: encode_search([], true, nil)

  defp build_search_response(page_rows, has_more_db?, cursor_fn) do
    paired =
      Enum.flat_map(page_rows, fn row ->
        Enum.map(safe_entry(row), &{row, &1})
      end)

    case paired do
      [] ->
        next_cursor =
          if has_more_db? and is_function(cursor_fn, 1),
            do: cursor_fn.(List.last(page_rows)),
            else: nil

        encode_search([], not has_more_db?, next_cursor)

      _non_empty ->
        {kept, last_row, omitted?, shrunk?} = fit_entries(paired, has_more_db?, cursor_fn)
        has_more_pages? = has_more_db? or omitted?
        complete? = not has_more_pages? and not shrunk?

        next_cursor =
          if has_more_pages? and is_function(cursor_fn, 1) and not is_nil(last_row),
            do: cursor_fn.(last_row),
            else: nil

        encode_search(kept, complete?, next_cursor)
    end
  end

  defp req!({:ok, v}), do: v

  defp req!({:error, :unavailable}),
    do: raise("Workspace knowledge is temporarily unavailable.")

  defp req!(_), do: raise("Workspace knowledge is not available in this workspace.")

  defp resolve_scope(ctx) do
    with {:ok, {tid, gid, aid}} <- resolve_identity(ctx) do
      case ctx_role(ctx) do
        "worker" -> WorkspaceKnowledgeScope.resolve_read(tid, gid)
        role when role in ["", "router"] -> WorkspaceKnowledgeScope.resolve(tid, gid, aid)
        _other -> :none
      end
    else
      _ -> :none
    end
  end

  @ordinary_policies [
    :guest_policy,
    :collaboration_policy,
    :privacy_cft_policy,
    :cross_swarm_ask_policy,
    :cxo_dreaming_policy,
    :group_triage_policy,
    :recommendation_policy
  ]

  defp restricted_policy?(ctx) when is_map(ctx) do
    disclosure = Map.get(ctx, :tool_disclosure, Map.get(ctx, "tool_disclosure"))

    Enum.any?(@ordinary_policies, fn key ->
      policy_restricted?(fetch_key(ctx, key)) or policy_restricted?(fetch_key(disclosure, key))
    end) or
      not is_nil(fetch_key(ctx, :inspector_policy)) or
      not is_nil(fetch_key(disclosure, :inspector_policy))
  end

  defp restricted_policy?(_), do: true

  defp policy_restricted?(v) when v in [nil, :ordinary, "ordinary"], do: false
  defp policy_restricted?(_), do: true

  defp fetch_key(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} when not is_nil(val) -> val
      _ -> Map.get(map, Atom.to_string(key))
    end
  end

  defp fetch_key(_other, _key), do: nil

  defp ctx_role(ctx), do: ctx_str(ctx, :role)

  defp resolve_identity(ctx) when is_map(ctx) do
    {aid, tid, gid} = {ctx_str(ctx, :agent_id), ctx_str(ctx, :tenant_id), ctx_str(ctx, :group_id)}

    cond do
      Ids.valid_agent_id?(aid) ->
        {dg, dt} = {Ids.group_id_from_agent!(aid), Ids.tenant_id_from_agent!(aid)}

        if (tid == "" or tid == dt) and (gid == "" or gid == dg),
          do: {:ok, {dt, dg, aid}},
          else: :error

      aid != "" and not String.starts_with?(aid, "agt1_") and tid != "" and gid != "" ->
        {:ok, {tid, gid, aid}}

      true ->
        :error
    end
  end

  defp resolve_identity(_), do: :error

  defp maybe_put(map, _k, v) when v in [nil, ""], do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)

  @doc false
  def safe_entry(%{entry_id: id, kind: k, updated_at: ts, payload: p} = entry) do
    {s, v, refs} =
      {to_string(p["subject"] || ""), to_string(p["value"] || ""), List.wrap(p["source_refs"])}

    if Enum.any?([s, v, "#{s}: #{v}" | refs], &CredentialRedaction.contains_credential?/1) do
      []
    else
      next_iso =
        with "follow_up" <- k,
             %DateTime{} = dt <- entry[:next_check_at],
             do: dt |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
             else: (_ -> nil)

      basis =
        if k == "follow_up" and p["follow_up_basis"] in @follow_up_bases,
          do: p["follow_up_basis"]

      [
        %{
          "entry_id" => id,
          "kind" => k,
          "subject" => s,
          "value" => v,
          "source_refs" => refs,
          "updated_at_ms" => ts
        }
        |> maybe_put("updated_at", if(is_integer(ts) and ts > 0, do: iso_utc(ts)))
        |> maybe_put("next_check_at", next_iso)
        |> maybe_put("follow_up_basis", basis)
      ]
    end
  end

  defp iso_utc(ms),
    do:
      ms
      |> DateTime.from_unix!(:millisecond)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

  defp fit_entries(paired, has_more_db?, cursor_fn) do
    total = length(paired)

    {kept, last_row, omitted?, shrunk?} =
      paired
      |> Enum.with_index()
      |> Enum.reduce_while({[], nil, false, false}, fn {{row, e}, idx},
                                                       {acc, prev_row, _omitted?, was_shrunk?} ->
        has_next_page? = idx < total - 1 or has_more_db?

        test_cursor =
          if has_next_page? and is_function(cursor_fn, 1), do: cursor_fn.(row), else: nil

        test_complete? = not has_next_page? and not was_shrunk?
        cand = Enum.reverse([e | acc])

        cond do
          byte_size(encode_search(cand, test_complete?, test_cursor)) <= @max_bytes ->
            {:cont, {[e | acc], row, false, was_shrunk?}}

          acc == [] ->
            shrunk = shrink_entry_to_fit(e, false, test_cursor)
            {:cont, {[shrunk], row, false, true}}

          byte_size(encode_search([e], false, test_cursor)) > @max_bytes ->
            shrunk =
              e
              |> Map.put("value", truncate_utf8(e["value"], 512))
              |> Map.put("truncated", true)

            if byte_size(encode_search(Enum.reverse([shrunk | acc]), false, test_cursor)) <=
                 @max_bytes,
               do: {:cont, {[shrunk | acc], row, false, true}},
               else: {:halt, {acc, prev_row, true, was_shrunk?}}

          true ->
            {:halt, {acc, prev_row, true, was_shrunk?}}
        end
      end)

    {Enum.reverse(kept), last_row, omitted?, shrunk?}
  end

  defp shrink_entry_to_fit(entry, final?, test_cursor) do
    step1 =
      entry
      |> Map.put("value", truncate_utf8(entry["value"], 512))
      |> Map.put("truncated", true)

    if byte_size(encode_search([step1], final?, test_cursor)) <= @max_bytes do
      step1
    else
      step2 = shrink_source_refs(step1, final?, test_cursor)

      if byte_size(encode_search([step2], final?, test_cursor)) <= @max_bytes do
        step2
      else
        step3 = Map.put(step2, "subject", truncate_utf8(step2["subject"], 160))

        if byte_size(encode_search([step3], final?, test_cursor)) <= @max_bytes do
          step3
        else
          Map.put(step3, "value", truncate_utf8(step3["value"], 128))
        end
      end
    end
  end

  defp shrink_source_refs(entry, final?, test_cursor) do
    refs = List.wrap(entry["source_refs"])

    kept_refs =
      Enum.reduce_while(refs, [], fn ref, acc ->
        candidate = Map.put(entry, "source_refs", Enum.reverse([ref | acc]))

        if byte_size(encode_search([candidate], final?, test_cursor)) <= @max_bytes,
          do: {:cont, [ref | acc]},
          else: {:halt, acc}
      end)
      |> Enum.reverse()

    Map.put(entry, "source_refs", kept_refs)
  end

  defp encode_cursor(row, :recent, kinds, _due_before) do
    dt =
      case row[:updated_at_dt] do
        %DateTime{} = updated_dt -> updated_dt
        _ -> DateTime.from_unix!(row.updated_at, :millisecond)
      end

    %{
      "v" => 1,
      "m" => "recent",
      "k" => Enum.sort(kinds),
      "t" => DateTime.to_iso8601(dt),
      "id" => Base.url_encode64(row.entry_id, padding: false)
    }
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp encode_cursor(row, :due, kinds, %DateTime{} = due_before) do
    %{
      "v" => 1,
      "m" => "due",
      "k" => Enum.sort(kinds),
      "t" => DateTime.to_iso8601(row.next_check_at),
      "id" => Base.url_encode64(row.entry_id, padding: false),
      "db" => DateTime.to_iso8601(due_before)
    }
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp resolve_cursor!(nil, _kinds, true, due_before), do: {:due, nil, due_before}
  defp resolve_cursor!(nil, _kinds, false, _due_before), do: {:recent, nil, nil}

  defp resolve_cursor!(raw, kinds, due_only?, server_now) do
    expected_mode = if due_only?, do: "due", else: "recent"
    expected_kinds = Enum.sort(kinds)

    with {:ok, json} <- Base.url_decode64(raw, padding: false),
         {:ok, %{"v" => 1, "m" => mode, "k" => k, "t" => t, "id" => raw_id} = payload}
         when is_binary(mode) and is_list(k) and is_binary(t) and is_binary(raw_id) <-
           Jason.decode(json),
         true <- mode == expected_mode and k == expected_kinds,
         {:ok, id} <- Base.url_decode64(raw_id, padding: false),
         true <-
           String.valid?(id) and String.trim(id) != "" and byte_size(id) in 1..256 and
             not String.contains?(id, <<0>>),
         {:ok, t_dt, 0} <- DateTime.from_iso8601(t) do
      case {mode, payload} do
        {"recent", %{"db" => _}} ->
          raise "invalid 'cursor'"

        {"recent", map} when map_size(map) == 5 ->
          {:recent, {:recent, t_dt, id}, nil}

        {"due", %{"db" => db} = map} when is_binary(db) and map_size(map) == 6 ->
          with {:ok, db_dt, 0} <- DateTime.from_iso8601(db),
               true <- DateTime.compare(t_dt, db_dt) != :gt,
               true <-
                 match?(%DateTime{}, server_now) and DateTime.compare(db_dt, server_now) != :gt do
            {:due, {:due, t_dt, id}, db_dt}
          else
            _ -> raise "invalid 'cursor'"
          end

        _ ->
          raise "invalid 'cursor'"
      end
    else
      _ -> raise "invalid 'cursor'"
    end
  end

  @doc false
  def truncate_utf8(str, max) when byte_size(str) <= max, do: str
  def truncate_utf8(str, max), do: binary_part(str, 0, utf8_cut(str, max)) <> "..."

  defp utf8_cut(_str, 0), do: 0

  defp utf8_cut(str, n),
    do: if(String.valid?(binary_part(str, 0, n)), do: n, else: utf8_cut(str, n - 1))

  defp opt_str!(nil, _, _, _), do: nil

  defp opt_str!(raw, f, max, blank?) when is_binary(raw) do
    case String.trim(raw) do
      "" when blank? -> nil
      t when t != "" and byte_size(t) <= max -> t
      _ -> raise "'#{f}' must be 1..#{max} bytes"
    end
  end

  defp opt_str!(_, f, _, _), do: raise("'#{f}' must be a string")

  defp parse_due_only!(v) when v in [nil, false], do: false
  defp parse_due_only!(true), do: true
  defp parse_due_only!(_), do: raise("'due_only' must be a boolean")

  defp resolve_search_filters!(nil, true),
    do: {["follow_up"], SystemsClock.utc_now()}

  defp resolve_search_filters!(raw_kinds, true) do
    case parse_kinds!(raw_kinds) do
      ["follow_up"] -> {["follow_up"], SystemsClock.utc_now()}
      _ -> raise "'due_only' can only be used with kinds: [\"follow_up\"]"
    end
  end

  defp resolve_search_filters!(raw_kinds, false), do: {parse_kinds!(raw_kinds), nil}

  defp parse_follow_up_args!("follow_up", args) do
    raw_next =
      if is_nil(args["next_check_at"]),
        do: raise("'next_check_at' is required for follow_up"),
        else: args["next_check_at"]

    ms = parse_next_check_at_ms!(raw_next)
    eff_ms = div(ms, 1000) * 1000
    now_ms = SystemsClock.system_time(:millisecond)

    if eff_ms < now_ms - @max_follow_up_past_ms or eff_ms > now_ms + @max_follow_up_future_ms do
      raise "'next_check_at' must be within [now - 5m, now + 90d]"
    end

    basis = if is_nil(args["follow_up_basis"]), do: "agent_owned", else: args["follow_up_basis"]

    unless basis in @follow_up_bases,
      do: raise("'follow_up_basis' must be unconfirmed, reminder_confirmed, or agent_owned")

    {iso_utc(eff_ms), basis}
  end

  defp parse_follow_up_args!(_kind, args) do
    if not is_nil(args["next_check_at"]),
      do: raise("'next_check_at' is only allowed for follow_up")

    if not is_nil(args["follow_up_basis"]),
      do: raise("'follow_up_basis' is only allowed for follow_up")

    {nil, nil}
  end

  defp parse_next_check_at_ms!(ms) when is_integer(ms) and ms in @ms_range, do: ms

  defp parse_next_check_at_ms!(raw) when is_binary(raw) do
    case DateTime.from_iso8601(String.trim(raw)) do
      {:ok, dt, _offset} ->
        ms = DateTime.to_unix(dt, :millisecond)
        if ms in @ms_range, do: ms, else: raise("invalid 'next_check_at'")

      _ ->
        raise "invalid 'next_check_at'"
    end
  end

  defp parse_next_check_at_ms!(_), do: raise("invalid 'next_check_at'")

  defp parse_kinds!(nil), do: @kinds

  defp parse_kinds!(ks) when is_list(ks) and ks != [] do
    u = Enum.uniq(ks)
    if Enum.all?(u, &(&1 in @kinds)), do: u, else: raise("invalid 'kinds'")
  end

  defp parse_kinds!(_), do: raise("invalid 'kinds'")

  defp sanitize_text!(raw, f, max) when is_binary(raw) do
    c = raw |> String.trim() |> CredentialRedaction.withhold_bearer_credentials() |> String.trim()

    if c != "" and String.length(c) <= max,
      do: c,
      else: raise("'#{f}' must be 1..#{max} characters")
  end

  defp sanitize_text!(_, f, _), do: raise("'#{f}' is required")

  defp parse_resolve_note!(nil), do: nil

  defp parse_resolve_note!(raw) when is_binary(raw) do
    case String.trim(raw) do
      "" ->
        nil

      trimmed ->
        if CredentialRedaction.contains_credential?(trimmed) or
             CredentialRedaction.redact_untrusted_text(trimmed) != trimmed,
           do: raise("Credentials or secrets cannot be recorded in workspace knowledge.")

        c = trimmed |> CredentialRedaction.withhold_bearer_credentials() |> String.trim()
        if c == "" or String.length(c) > 500, do: raise("'note' must be 1..500 characters")
        c
    end
  end

  defp parse_resolve_note!(_), do: raise("'note' must be a string")

  defp parse_sources!(sources)
       when is_list(sources) and sources != [] and length(sources) <= 10 do
    max_ms = SystemsClock.system_time(:millisecond) + @max_future_skew_ms

    sources
    |> Enum.map(&verify_source!(&1, max_ms))
    |> Enum.reduce({[], %{}}, fn {ref, ms}, {acc, seen} ->
      case Map.fetch(seen, ref) do
        {:ok, ^ms} -> {acc, seen}
        {:ok, _} -> raise "Conflicting timestamps for #{inspect(ref)}"
        :error -> {[{ref, ms} | acc], Map.put(seen, ref, ms)}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp parse_sources!(_), do: raise("'sources' must be 1..10 source objects")

  defp verify_source!(%{} = src, max_ms) do
    ref = opt_str!(src["ref"], "ref", 512, false) || raise("Each source requires 'ref'")

    if CredentialRedaction.contains_credential?(ref),
      do: raise("Credentials or signed URLs cannot be stored in source refs.")

    ms =
      case {slack_ref_ms(ref), src["timestamp"]} do
        {{:ok, m}, ts} when ts in [nil, ""] ->
          m

        {{:ok, m}, ts} ->
          if parse_ts_ms(ts) == {:ok, m},
            do: m,
            else: raise("Source 'timestamp' conflicts with #{inspect(ref)}")

        {:none, ts} ->
          case parse_ts_ms(ts) do
            {:ok, m} -> m
            :error -> raise "Source #{inspect(ref)} requires a verifiable 'timestamp'"
          end
      end

    if ms > max_ms, do: raise("Source timestamp cannot be in the future.")
    {ref, ms}
  end

  defp verify_source!(_, _), do: raise("Each source must be an object with 'ref'")

  defp slack_ref_ms(ref) do
    case URI.parse(ref) do
      %{scheme: s, path: p} when s in ~w(http https) and is_binary(p) ->
        with [_, d] <- Regex.run(@slack_permalink, p),
             ms when ms in @ms_range <- div(String.to_integer(d), 1000),
             do: {:ok, ms},
             else: (_ -> :none)

      %{scheme: "slack", path: p} when is_binary(p) ->
        with seg when is_binary(seg) <- p |> String.split("/", trim: true) |> List.last(),
             true <- Regex.match?(@slack_ts, seg),
             {:ok, ms} when ms in @ms_range <- TriageProductRuntime.parse_message_ts_ms(seg),
             do: {:ok, ms},
             else: (_ -> :none)

      _ ->
        :none
    end
  rescue
    ArgumentError -> :none
  end

  defp parse_ts_ms(ms) when is_integer(ms) and ms in @ms_range, do: {:ok, ms}

  defp parse_ts_ms(raw) when is_binary(raw) do
    t = String.trim(raw)

    with false <- Regex.match?(~r/\A\d+\z/, t),
         {:ok, ms} when ms in @ms_range <- TriageProductRuntime.parse_message_ts_ms(t),
         do: {:ok, ms},
         else: (_ -> :error)
  end

  defp parse_ts_ms(_), do: :error

  defp ctx_str(ctx, key),
    do: ctx |> Map.get(key, Map.get(ctx, Atom.to_string(key), "")) |> to_string() |> String.trim()
end
