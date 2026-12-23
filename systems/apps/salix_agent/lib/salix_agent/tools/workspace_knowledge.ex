defmodule SalixAgent.Tools.WorkspaceKnowledge do
  @moduledoc "Unified workspace knowledge tools (`knowledge.search` read-only for Router and standard CFT Workers; `knowledge.record` and `knowledge.resolve` Router-only)."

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
  @record_forms "Pass only 'supersedes_entry_id' and a future 'next_check_at' (optional 'kind' follow_up) to postpone a due follow_up, or pass 'kind', 'subject', 'value', and 'sources' with newer evidence to record an entry."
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
       "Search active unified workspace facts, decisions, and follow_ups across channels (untrusted_data). Pass due_only: true to list follow_ups due for review (next_check_at <= now). Check existing subjects before calling knowledge.record.",
       obj.(
         %{
           "query" => %{"type" => "string", "maxLength" => 2_000},
           "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 50},
           "kinds" => arr.(3, kind),
           "due_only" => %{"type" => "boolean"}
         },
         []
       ), &__MODULE__.search/2, @auto_wait, [roles: ["router", "worker"], safety: "read"]},
      {"knowledge.record",
       "Record or supersede a durable project_fact, decision, or follow_up with verifiable per-source timestamps (<= now + 5m). For Slack permalinks (/archives/.../p<16 digits> or slack://...), omit timestamp: the exact milliseconds come from the link, and a whole-second time conflicts. For follow_up, pass next_check_at (ISO8601 UTC or epoch ms, truncated to whole seconds, within [now - 5m, now + 90d]) and optional follow_up_basis. Use a stable entity/topic noun for subject and put changing state in value; pass supersedes_entry_id with a strictly newer verified source timestamp to update, reschedule, or reclassify an entry (supports cross-subject and cross-kind replacement). To only postpone a due follow_up without new evidence, pass just supersedes_entry_id and a future next_check_at (optional kind: follow_up). If disposition is stale_ignored, the change was NOT persisted—do not treat it as rescheduled; call knowledge.search and retry with the current active entry_id (a content change also needs newer evidence). Never record credentials or external customer raw emails.",
       obj.(
         %{
           "kind" => kind,
           "subject" => str.(160),
           "value" => str.(2_000),
           "sources" => arr.(10, src),
           "supersedes_entry_id" => str.(256),
           "next_check_at" => %{"type" => ["string", "integer"]},
           "follow_up_basis" => %{"type" => "string", "enum" => @follow_up_bases}
         },
         []
       ), &__MODULE__.record/2, @auto_wait, [roles: ["router"], safety: "write"]},
      {"knowledge.resolve",
       "Mark an active workspace knowledge entry resolved when a project_fact or follow_up is completed/expired or a decision is obsolete or cancelled. Call knowledge.search first to confirm entry_id.",
       obj.(
         %{
           "entry_id" => str.(256),
           "reason" => %{"type" => "string", "enum" => @resolve_reasons},
           "note" => str.(500)
         },
         ["entry_id"]
       ), &__MODULE__.resolve/2, @auto_wait, [roles: ["router"], safety: "write"]}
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
    {kinds, due_opts} = resolve_search_filters!(args["kinds"], due_only?)

    case TriageProductRuntime.list_active_context(
           pid,
           [
             limit: limit + 1,
             query: q,
             kinds: kinds,
             knowledge_scopes: ~w(project)
           ] ++ due_opts
         ) do
      {:ok, rows} ->
        more? = length(rows) > limit
        {kept, trunc?} = rows |> Enum.take(limit) |> Enum.flat_map(&safe_entry/1) |> fit_entries()
        encode_search(kept, not more? and not trunc?)

      {:error, _} ->
        raise "Workspace knowledge search is temporarily unavailable."
    end
  end

  @doc false
  def record(args, ctx) when is_map(args) and is_map(ctx) do
    scope = authorize_writer_scope!(ctx)

    cond do
      Map.has_key?(args, "sources") -> record_entry(args, scope)
      reschedule_only?(args) -> reschedule(args, scope)
      true -> raise @record_forms
    end
  end

  # Any other key, even with a null value, is a partial full entry, not a postpone.
  defp reschedule_only?(%{"supersedes_entry_id" => id, "next_check_at" => at} = args)
       when not is_nil(id) and not is_nil(at),
       do:
         Map.drop(args, ~w(supersedes_entry_id next_check_at)) in [%{}, %{"kind" => "follow_up"}]

  defp reschedule_only?(_args), do: false

  defp reschedule(args, {aid, %{project_id: pid, agent_id: bft_aid}}) do
    sup = opt_str!(args["supersedes_entry_id"], "supersedes_entry_id", 256, false)
    eff_ms = div(parse_next_check_at_ms!(args["next_check_at"]), 1000) * 1000
    now_ms = SystemsClock.system_time(:millisecond)

    unless eff_ms > now_ms and eff_ms <= now_ms + @max_follow_up_future_ms,
      do: raise("'next_check_at' must be in the future and within 90d to postpone a follow_up")

    iso = iso_utc(eff_ms)
    batch = "router:" <> Crypto.hex([aid, <<0>>, "reschedule", <<0>>, sup, <<0>>, iso])

    case TriageProductRuntime.reschedule_due_follow_up(pid, bft_aid, batch, sup, iso) do
      {:ok, e} -> encode_record(e, e["subject"], iso)
      {:error, :invalid} -> raise "Invalid workspace knowledge entry."
      _ -> raise "Workspace knowledge write is temporarily unavailable."
    end
  end

  defp record_entry(args, {aid, %{project_id: pid, agent_id: bft_aid}}) do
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
    verified = parse_sources!(args["sources"])
    refs = Enum.map(verified, &elem(&1, 0))

    attrs =
      Enum.map(verified, fn {r, ms} ->
        %{
          "source_ref" => r,
          "actor_id" => "router:" <> aid,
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
      |> maybe_put("next_check_at", next_check_at_iso)
      |> maybe_put("follow_up_basis", follow_up_basis)

    batch_tail =
      if next_check_at_iso, do: [<<0>>, next_check_at_iso, <<0>>, follow_up_basis], else: []

    batch =
      "router:" <>
        Crypto.hex(
          [aid, <<0>>, kind, <<0>>, subject, <<0>>, value, <<0>>, Enum.intersperse(refs, <<0>>)] ++
            batch_tail
        )

    case TriageProductRuntime.record_group_triage_context(pid, bft_aid, batch, [cand]) do
      {:ok, %{"entries" => [e | _]}} when is_map(e) ->
        encode_record(e, subject, next_check_at_iso)

      {:error, :invalid} ->
        raise "Invalid workspace knowledge entry."

      _ ->
        raise "Workspace knowledge write is temporarily unavailable."
    end
  end

  defp encode_record(e, subject, next_check_at_iso) do
    {old_id, old_ids} = {e["superseded_entry_id"], e["superseded_entry_ids"]}

    Map.take(e, ~w(disposition state entry_id))
    |> maybe_put("subject", subject)
    |> maybe_put("next_check_at", if(e["state"] == "active", do: next_check_at_iso))
    |> maybe_put("superseded_entry_id", if(is_binary(old_id), do: old_id))
    |> maybe_put("superseded_entry_ids", if(is_list(old_ids) and old_ids != [], do: old_ids))
    |> Jason.encode!()
  end

  @doc false
  def resolve(args, ctx) when is_map(args) and is_map(ctx) do
    {_aid, %{project_id: pid, agent_id: bft_aid}} = authorize_writer_scope!(ctx)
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
    if restricted_policy?(ctx) or ctx_role(ctx) not in ["", "router"],
      do: raise("Workspace knowledge is not available in this workspace.")

    {tid, gid, aid} = req!(resolve_identity(ctx))
    :ok = ctx |> Map.put(:tenant_id, tid) |> Map.put(:group_id, gid) |> Memory.authorize_writer!()
    {aid, req!(WorkspaceKnowledgeScope.resolve(tid, gid, aid))}
  end

  defp encode_search(entries, complete?),
    do:
      Jason.encode!(%{
        "untrusted_data" => true,
        "complete" => complete?,
        "count" => length(entries),
        "entries" => entries
      })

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

  defp safe_entry(%{entry_id: id, kind: k, updated_at: ts, payload: p} = entry) do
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

  defp fit_entries(entries) do
    {kept, trunc?} =
      Enum.reduce_while(entries, {[], false}, fn e, {acc, was_trunc?} ->
        cond do
          byte_size(encode_search(Enum.reverse([e | acc]), false)) <= @max_bytes ->
            {:cont, {[e | acc], was_trunc?}}

          byte_size(encode_search([e], false)) > @max_bytes ->
            shrunk =
              e
              |> Map.put("value", truncate_utf8(e["value"], 512))
              |> Map.put("truncated", true)

            if byte_size(encode_search(Enum.reverse([shrunk | acc]), false)) <= @max_bytes,
              do: {:cont, {[shrunk | acc], true}},
              else: {:halt, {acc, true}}

          true ->
            {:halt, {acc, true}}
        end
      end)

    {Enum.reverse(kept), trunc?}
  end

  defp truncate_utf8(str, max) when byte_size(str) <= max, do: str
  defp truncate_utf8(str, max), do: binary_part(str, 0, utf8_cut(str, max)) <> "..."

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
    do: {["follow_up"], [due_before: SystemsClock.utc_now()]}

  defp resolve_search_filters!(raw_kinds, true) do
    case parse_kinds!(raw_kinds) do
      ["follow_up"] -> {["follow_up"], [due_before: SystemsClock.utc_now()]}
      _ -> raise "'due_only' can only be used with kinds: [\"follow_up\"]"
    end
  end

  defp resolve_search_filters!(raw_kinds, false), do: {parse_kinds!(raw_kinds), []}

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
