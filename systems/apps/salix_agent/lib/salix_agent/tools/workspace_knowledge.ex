defmodule SalixAgent.Tools.WorkspaceKnowledge do
  @moduledoc "Router-role unified workspace knowledge tools (`knowledge.search`, `knowledge.record`)."

  alias SalixAgent.Ports.WorkspaceKnowledgeScope
  alias SalixAgent.Tools.{AsyncPolicy, Memory}
  alias SalixStore.{CredentialRedaction, Crypto, Ids, TriageProductRuntime}

  @auto_wait AsyncPolicy.normal_tool_auto_wait_seconds()
  @max_bytes 16_384
  @max_future_skew_ms 300_000
  @ms_range 1_000_000_000_000..99_999_999_999_999
  @kinds ~w(project_fact decision)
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
       "Search active unified workspace facts and decisions across channels (untrusted_data). Check existing subjects before calling knowledge.record.",
       obj.(
         %{
           "query" => %{"type" => "string", "maxLength" => 2_000},
           "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 50},
           "kinds" => arr.(2, kind)
         },
         []
       ), &__MODULE__.search/2, @auto_wait, [roles: ["router"], safety: "read"]},
      {"knowledge.record",
       "Record or supersede a durable project_fact or decision with verifiable per-source timestamps (<= now + 5m). Use a stable entity/topic noun for subject and put changing state in value; pass supersedes_entry_id to update or reclassify an entry (supports cross-subject and cross-kind replacement). If disposition is stale_ignored with a different entry_id, call knowledge.search and retry with the current active entry_id. Never record credentials or external customer raw emails.",
       obj.(
         %{
           "kind" => kind,
           "subject" => str.(160),
           "value" => str.(2_000),
           "sources" => arr.(10, src),
           "supersedes_entry_id" => str.(256)
         },
         ~w(kind subject value sources)
       ), &__MODULE__.record/2, @auto_wait, [roles: ["router"], safety: "write"]}
    ]
  end

  def disclosure_fingerprint("router", tid, gid, aid) do
    with {:ok, %{project_id: p, agent_id: a}} <-
           resolve_scope(%{tenant_id: tid, group_id: gid, agent_id: aid}),
         do: {p, a}
  end

  def disclosure_fingerprint(_, _, _, _), do: :none

  def available?(ctx) when is_map(ctx), do: match?({:ok, _}, resolve_scope(ctx))
  def available?(_), do: false

  @doc false
  def search(args, ctx) when is_map(args) and is_map(ctx) do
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

    kinds = parse_kinds!(args["kinds"])

    case TriageProductRuntime.list_active_context(pid,
           limit: limit + 1,
           query: q,
           kinds: kinds,
           knowledge_scopes: ~w(project)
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
    {tid, gid, aid} = req!(resolve_identity(ctx))
    :ok = ctx |> Map.put(:tenant_id, tid) |> Map.put(:group_id, gid) |> Memory.authorize_writer!()
    %{project_id: pid, agent_id: bft_aid} = req!(WorkspaceKnowledgeScope.resolve(tid, gid, aid))

    kind =
      if args["kind"] in @kinds,
        do: args["kind"],
        else: raise("'kind' must be project_fact or decision")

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
      |> then(&if(sup, do: Map.put(&1, "supersedes_entry_id", sup), else: &1))

    batch =
      "router:" <>
        Crypto.hex([
          aid,
          <<0>>,
          kind,
          <<0>>,
          subject,
          <<0>>,
          value,
          <<0>>,
          Enum.intersperse(refs, <<0>>)
        ])

    case TriageProductRuntime.record_group_triage_context(pid, bft_aid, batch, [cand]) do
      {:ok, %{"entries" => [e | _]}} when is_map(e) ->
        %{
          "disposition" => e["disposition"],
          "state" => e["state"],
          "entry_id" => e["entry_id"],
          "subject" => subject
        }
        |> then(
          &if(is_binary(e["superseded_entry_id"]),
            do: Map.put(&1, "superseded_entry_id", e["superseded_entry_id"]),
            else: &1
          )
        )
        |> then(
          &if(is_list(e["superseded_entry_ids"]) and e["superseded_entry_ids"] != [],
            do: Map.put(&1, "superseded_entry_ids", e["superseded_entry_ids"]),
            else: &1
          )
        )
        |> Jason.encode!()

      {:error, :invalid} ->
        raise "Invalid workspace knowledge entry."

      _ ->
        raise "Workspace knowledge write is temporarily unavailable."
    end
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
  defp req!(_), do: raise("Workspace knowledge is not available in this workspace.")

  defp resolve_scope(ctx) do
    with {:ok, {tid, gid, aid}} <- resolve_identity(ctx),
         do: WorkspaceKnowledgeScope.resolve(tid, gid, aid),
         else: (_ -> :none)
  end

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

  defp safe_entry(%{entry_id: id, kind: k, updated_at: ts, payload: p}) do
    {s, v, refs} =
      {to_string(p["subject"] || ""), to_string(p["value"] || ""), List.wrap(p["source_refs"])}

    if Enum.any?([s, v, "#{s}: #{v}" | refs], &CredentialRedaction.contains_credential?/1),
      do: [],
      else: [
        %{
          "entry_id" => id,
          "kind" => k,
          "subject" => s,
          "value" => v,
          "source_refs" => refs,
          "updated_at_ms" => ts
        }
      ]
  end

  defp fit_entries(entries) do
    {kept, trunc?} =
      Enum.reduce_while(entries, {[], false}, fn e, {acc, _} ->
        if byte_size(encode_search(Enum.reverse([e | acc]), false)) <= @max_bytes,
          do: {:cont, {[e | acc], false}},
          else: {:halt, {acc, true}}
      end)

    {Enum.reverse(kept), trunc?}
  end

  defp opt_str!(nil, _, _, _), do: nil

  defp opt_str!(raw, f, max, blank?) when is_binary(raw) do
    case String.trim(raw) do
      "" when blank? -> nil
      t when t != "" and byte_size(t) <= max -> t
      _ -> raise "'#{f}' must be 1..#{max} bytes"
    end
  end

  defp opt_str!(_, f, _, _), do: raise("'#{f}' must be a string")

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
