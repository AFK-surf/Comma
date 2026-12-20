defmodule CommaWeb.ProactiveOwnerContext do
  @moduledoc """
  Unified per-check owner context loaded once by `CommaWeb.ProactiveCheck`
  before batch screening.

  Consolidates known Home matters, portrait statements, on-demand notebook,
  active group worker anchors, member identity, and the read-only research
  snapshot (memory, pool, owner station tasks) with explicit load status so
  degraded personal reads are observable rather than silently empty.
  """

  require Logger

  alias Comma.MemberSourceItems

  alias CommaWeb.{
    MemberPortrait,
    ProactiveCheck,
    ProactiveNotebook,
    ProactiveOwner,
    ProactiveResearch
  }

  alias SalixAgent.StandingMemoryPort
  alias SalixStore.StandingMemoryPolicy

  @max_standing_memory_items 24
  @max_standing_memory_bytes 2_048
  @standing_kind_priority %{
    "correction" => 0,
    "preference" => 1,
    "routing_hint" => 2,
    "decision" => 3
  }

  @github_resource_path_re ~r/^\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/(pull|issues|actions\/runs)\/(\d+)(?:\/|$)/i
  @alert_subject_re ~r/^\s*\[\s*alert(?:\s*[-:：][^\]\r\n]*)?\s*\]\s*(.+?)\s*$/iu
  @resolved_alert_subject_re ~r/^\s*\[\s*resolved(?:\s*[-:：][^\]\r\n]*)?\s*\]\s*(.+?)\s*$/iu
  @alert_angle_sender_re ~r/^([^<>]*?)<([A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})>\s*$/u
  @alert_bare_email_re ~r/^\s*([A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})\s*$/
  @alert_via_split_re ~r/^(.+)\s+via\s+(.+)$/iu
  @alert_via_word_re ~r/\bvia\b/iu
  @alert_monitoring_origin_re ~r/(?:^|[^a-z0-9])(?:alerts?|alerting|monitor(?:ing)?|pagerduty|opsgenie|datadog|grafana|sentry|cloudwatch|no-?reply|notifications?|status|incident|bot|system)(?:$|[^a-z0-9])/iu

  defstruct personal?: false,
            timezone: "Etc/UTC",
            identity: %{},
            known: [],
            statements: [],
            standing_memory: [],
            notebook: nil,
            worker_anchors: MapSet.new(),
            github_anchors: MapSet.new(),
            healthy_github_source_ids: MapSet.new(),
            resolved_alert_anchors: %{},
            recent_consents: [],
            research_snapshot: %{},
            status: %{}

  @type source_status :: {:ok, non_neg_integer()} | :skipped | {:error, term()}
  @type t :: %__MODULE__{
          personal?: boolean(),
          timezone: String.t(),
          identity: map(),
          known: [map()],
          statements: [map()],
          standing_memory: [map()],
          notebook: String.t() | nil,
          worker_anchors: MapSet.t(),
          github_anchors: MapSet.t(),
          healthy_github_source_ids: MapSet.t(),
          resolved_alert_anchors: map(),
          recent_consents: [map()],
          research_snapshot: map(),
          status: %{
            optional(:memory) => source_status(),
            optional(:pool) => source_status(),
            optional(:station_tasks) => source_status(),
            optional(:standing_memory) => source_status()
          }
        }

  @doc "Loads all read-only owner context for one screening pass."
  @spec load(map(), map(), String.t(), map(), map(), DateTime.t()) :: t()
  def load(workspace, ctx, home, profile, conversation, %DateTime{} = at) do
    personal? = ProactiveOwner.single_owner_workspace?(workspace, profile.user_id)
    known = ProactiveCheck.matters(conversation, profile.user_id, at)
    statements = MemberPortrait.statements(workspace)

    notebook =
      ProactiveNotebook.context(workspace, profile.user_id, ctx.agent_id, %{
        ctx: ctx,
        home: home,
        conversation: conversation,
        profile: profile,
        portrait: statements
      })

    worker_anchors = ProactiveCheck.active_worker_anchors(ctx.group_id)
    recent_consents = ProactiveCheck.recent_member_consents(workspace["id"], profile.user_id, at)
    research_snapshot = ProactiveResearch.snapshot(workspace, ctx, profile, at)

    {standing_memory, standing_memory_status} =
      load_standing_memory(workspace, ctx, profile, personal?, at)

    {github_anchors, healthy_github_source_ids} =
      load_github_anchors(profile, research_snapshot, at)

    resolved_alert_anchors = load_resolved_alert_anchors(research_snapshot)

    identity =
      profile
      |> ProactiveCheck.member_identity()
      |> ProactiveCheck.attach_recent_connections(recent_consents)

    status = %{
      memory: Map.get(research_snapshot, :memory_docs_status, :skipped),
      pool: Map.get(research_snapshot, :pool_docs_status, {:ok, 0}),
      station_tasks: Map.get(research_snapshot, :station_docs_status, :skipped),
      standing_memory: standing_memory_status
    }

    degraded =
      Enum.filter(status, fn {_k, v} -> match?({:error, _}, v) end)

    if degraded != [] do
      Logger.warning(
        "proactive_owner_context_degraded group_id=#{inspect(ctx[:group_id])} " <>
          "user_id=#{inspect(profile.user_id)} degraded=#{inspect(degraded)}"
      )
    end

    %__MODULE__{
      personal?: personal?,
      timezone: profile.timezone || "Etc/UTC",
      identity: identity,
      known: known,
      statements: statements,
      standing_memory: standing_memory,
      notebook: notebook,
      worker_anchors: worker_anchors,
      github_anchors: github_anchors,
      healthy_github_source_ids: healthy_github_source_ids,
      resolved_alert_anchors: resolved_alert_anchors,
      recent_consents: recent_consents,
      research_snapshot: research_snapshot,
      status: status
    }
  end

  @doc "Projects the loaded owner context into the pipeline context map."
  @spec to_pipeline_ctx(t(), [map()]) :: map()
  def to_pipeline_ctx(%__MODULE__{} = owner_ctx, history) when is_list(history) do
    %{
      history: history,
      timezone: owner_ctx.timezone,
      statements: owner_ctx.statements,
      standing_memory: owner_ctx.standing_memory,
      known: owner_ctx.known,
      notebook: owner_ctx.notebook,
      identity: owner_ctx.identity,
      worker_anchors: owner_ctx.worker_anchors,
      github_anchors: owner_ctx.github_anchors,
      healthy_github_source_ids: owner_ctx.healthy_github_source_ids,
      resolved_alert_anchors: owner_ctx.resolved_alert_anchors,
      recent_consents: owner_ctx.recent_consents
    }
  end

  @doc false
  def canonical_github_anchor(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: "https", host: host, path: path}
      when is_binary(host) and is_binary(path) ->
        if String.downcase(host) == "github.com" do
          case Regex.run(@github_resource_path_re, path) do
            [_, repo, kind, id] ->
              "github:#{String.downcase(repo)}/#{String.downcase(kind)}/#{id}"

            _ ->
              nil
          end
        end

      _ ->
        nil
    end
  end

  def canonical_github_anchor(_), do: nil

  @doc false
  def normalized_alert_subject(title) when is_binary(title) do
    extract_normalized_prefixed_subject(title, @alert_subject_re)
  end

  def normalized_alert_subject(_), do: nil

  @doc false
  def normalized_resolved_alert_subject(title) when is_binary(title) do
    extract_normalized_prefixed_subject(title, @resolved_alert_subject_re)
  end

  def normalized_resolved_alert_subject(_), do: nil

  defp extract_normalized_prefixed_subject(title, regex) do
    case Regex.run(regex, title) do
      [_, body] ->
        norm =
          body
          |> String.downcase()
          |> String.replace(~r/\s+/u, " ")
          |> String.trim()

        if String.length(norm) >= 6, do: norm, else: nil

      _ ->
        nil
    end
  end

  @doc false
  def automated_alert_sender_identity(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" or byte_size(raw) >= 240 ->
        nil

      match = Regex.run(@alert_angle_sender_re, trimmed) ->
        [_, display, email] = match
        mailbox = String.downcase(email)
        unquoted_display = strip_outer_quotes(display)

        case Regex.run(@alert_via_split_re, unquoted_display) do
          [_, origin, _group] ->
            norm_origin =
              origin
              |> strip_outer_quotes()
              |> String.downcase()
              |> String.replace(~r/\s+/u, " ")
              |> String.trim()

            if norm_origin != "" and Regex.match?(@alert_monitoring_origin_re, norm_origin),
              do: {:via, norm_origin, mailbox},
              else: nil

          _ ->
            if not Regex.match?(@alert_via_word_re, unquoted_display) and
                 Regex.match?(@alert_monitoring_origin_re, trimmed),
               do: {:direct, mailbox},
               else: nil
        end

      match = Regex.run(@alert_bare_email_re, trimmed) ->
        mailbox = match |> Enum.at(1) |> String.downcase()

        if Regex.match?(@alert_monitoring_origin_re, mailbox),
          do: {:direct, mailbox},
          else: nil

      true ->
        nil
    end
  end

  def automated_alert_sender_identity(_), do: nil

  defp strip_outer_quotes(str) do
    trimmed = String.trim(str)

    cond do
      byte_size(trimmed) >= 2 and String.starts_with?(trimmed, "\"") and
          String.ends_with?(trimmed, "\"") ->
        trimmed |> String.slice(1..-2//1) |> strip_outer_quotes()

      byte_size(trimmed) >= 2 and String.starts_with?(trimmed, "'") and
          String.ends_with?(trimmed, "'") ->
        trimmed |> String.slice(1..-2//1) |> strip_outer_quotes()

      true ->
        trimmed
    end
  end

  @doc false
  def load_resolved_alert_anchors(research_snapshot) do
    research_snapshot
    |> Map.get(:pool_docs, [])
    |> Enum.reduce(%{}, fn doc, acc ->
      with true <- is_map(doc) and doc["toolkit"] in ~w(gmail outlook),
           source_id when is_binary(source_id) and source_id != "" <- doc["source_id"],
           sender when is_tuple(sender) <- automated_alert_sender_identity(doc["sender"]),
           subject when is_binary(subject) <- normalized_resolved_alert_subject(doc["title"]),
           iso when is_binary(iso) and iso != "" <- doc["message_timestamp"],
           {:ok, dt, _offset} <- DateTime.from_iso8601(iso) do
        ts_ms = DateTime.to_unix(dt, :millisecond)
        Map.update(acc, {source_id, sender, subject}, ts_ms, &max(&1, ts_ms))
      else
        _ -> acc
      end
    end)
  end

  @github_fresh_max_s 6 * 3_600

  defp load_github_anchors(profile, research_snapshot, %DateTime{} = at) do
    enabled_ids =
      profile.sources
      |> List.wrap()
      |> Enum.filter(fn s -> is_map(s) and s["toolkit"] == "github" and s["enabled"] == true end)
      |> Enum.map(&(&1["connectionId"] || &1["id"]))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> MapSet.new()

    if MapSet.size(enabled_ids) == 0 do
      {MapSet.new(), MapSet.new()}
    else
      healthy_ids =
        try do
          profile.id
          |> MemberSourceItems.states()
          |> Enum.filter(fn st ->
            MapSet.member?(enabled_ids, st.source_id) and
              st.toolkit == "github" and
              is_nil(st.failure) and
              match?(%DateTime{}, st.collected_at) and
              DateTime.diff(at, st.collected_at, :second) <= @github_fresh_max_s
          end)
          |> Enum.map(& &1.source_id)
          |> MapSet.new()
        rescue
          _ -> MapSet.new()
        end

      anchors =
        if MapSet.size(healthy_ids) == 0 do
          MapSet.new()
        else
          research_snapshot
          |> Map.get(:pool_docs, [])
          |> Enum.reduce(MapSet.new(), fn doc, acc ->
            if is_map(doc) and doc["toolkit"] == "github" and
                 MapSet.member?(healthy_ids, doc["source_id"]) do
              case canonical_github_anchor(doc["url"]) do
                anchor when is_binary(anchor) -> MapSet.put(acc, anchor)
                nil -> acc
              end
            else
              acc
            end
          end)
        end

      {anchors, healthy_ids}
    end
  end

  @doc false
  def project_standing_memory(statements) when is_list(statements) do
    statements
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%{"text" => text} = stmt, idx} when is_binary(text) ->
        if String.valid?(text) do
          trimmed =
            text
            |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
            |> String.replace(~r/\s+/u, " ")
            |> String.trim()

          if trimmed == "" or String.length(trimmed) < 2 do
            []
          else
            bounded_text =
              Comma.ProactiveText.slice_utf8(trimmed, StandingMemoryPolicy.max_statement_bytes())

            kind =
              case stmt["kind"] do
                k when k in ~w(preference decision routing_hint correction) -> k
                _ -> "preference"
              end

            origin =
              case stmt["origin"] do
                o when o in ~w(owner agent auto) -> o
                _ -> "auto"
              end

            pinned? = stmt["pinned"] == true
            owner? = origin == "owner"

            entry =
              %{"kind" => kind, "origin" => origin, "text" => bounded_text}
              |> then(&if(pinned?, do: Map.put(&1, "pinned", true), else: &1))

            priority =
              {if(pinned?, do: 0, else: 1), if(owner?, do: 0, else: 1),
               Map.get(@standing_kind_priority, kind, 4), idx}

            [{priority, entry}]
          end
        else
          []
        end

      _ ->
        []
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
    |> Enum.take(@max_standing_memory_items)
    |> bound_json_bytes(@max_standing_memory_bytes)
  end

  def project_standing_memory(_statements), do: []

  defp load_standing_memory(workspace, ctx, profile, personal?, %DateTime{} = at) do
    tenant_id = ctx[:tenant_id] || workspace["salix_tenant_id"]
    group_id = ctx[:group_id] || workspace["default_group_id"]
    agent_id = workspace["router_agent_id"] || ctx[:agent_id]
    uid = Map.get(profile, :user_id)

    cond do
      not personal? ->
        {[], :skipped}

      SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled, true) != true ->
        {[], :skipped}

      not (non_empty_string?(tenant_id) and non_empty_string?(group_id) and
             non_empty_string?(agent_id) and non_empty_string?(uid)) ->
        {[], :skipped}

      true ->
        case StandingMemoryPort.eligibility_with_memory(tenant_id, group_id, agent_id) do
          {:ok,
           %{
             eligible?: true,
             enabled?: true,
             privacy_group?: false,
             org_disabled?: false,
             sole_owner_user_id: ^uid
           }, %{} = memory} ->
            active =
              StandingMemoryPolicy.active_statements(
                memory.statements,
                Map.get(memory, :cursors) || %{},
                nil,
                0,
                at
              )

            projected = project_standing_memory(active)
            {projected, {:ok, length(projected)}}

          {:ok, _ineligible, _memory} ->
            {[], :skipped}

          {:error, :standing_memory_port_not_configured} ->
            {[], :skipped}

          {:error, _reason} ->
            {[], {:error, :standing_memory_unavailable}}
        end
    end
  rescue
    _ -> {[], {:error, :standing_memory_unavailable}}
  catch
    :exit, _ -> {[], {:error, :standing_memory_unavailable}}
  end

  defp bound_json_bytes(entries, max_bytes) do
    entries
    |> Enum.reduce_while([], fn entry, acc ->
      candidate = Enum.reverse([entry | acc])

      if byte_size(Jason.encode!(candidate)) <= max_bytes do
        {:cont, [entry | acc]}
      else
        {:halt, acc}
      end
    end)
    |> Enum.reverse()
  end

  defp non_empty_string?(v), do: is_binary(v) and String.trim(v) != ""
end
