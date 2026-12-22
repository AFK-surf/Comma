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
  @max_tr_background_bytes 1_600
  @max_tr_portrait_bytes 760
  @max_tr_standing_memory_bytes 760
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
  @fenced_code_re ~r/```[\s\S]*?```/u
  @inline_code_re ~r/`[^`\r\n]+`/u
  @bare_code_line_re ~r/^\s*(?:(?:export\s+)?(?:const|let|var)\s+[A-Za-z_$][A-Za-z0-9_$]*\s*(?:[:=].*|;)?|(?:export\s+)?(?:async\s+)?(?:def|defp|defmodule|func|function|class|struct|enum|interface)\s+[A-Za-z_$][A-Za-z0-9_$.]*.*|import\s+(?:[A-Z][A-Za-z0-9_.]*(?:\s*,.*)?|\{[^}]+\}\s+from\b.*|\*\s+as\s+\w+\s+from\b.*|[A-Za-z_$][\w$]*\s+from\s+['"].*|['"][^'"]+['"])|from\s+[A-Za-z0-9_.'"]+\s+import\b.*|[A-Za-z_][A-Za-z0-9_.\[\]]*\s*(?:=|\+=|-=|\*=|\/=|:=)\s*[^=].*|[A-Za-z_][A-Za-z0-9_.]*\([^)]*\)\s*;?)\s*$/u
  @url_strip_re ~r/<https?:\/\/[^>]+>|https?:\/\/[^\s<>()\[\]"'，。！？；：、（）【】《》“”‘’]+|<@[UW][A-Z0-9]+(?:\|[^>]+)?>|<#[A-Z0-9]+(?:\|[^>]+)?>/iu
  @kana_re ~r/[\x{3040}-\x{30FF}]/u
  @hangul_re ~r/[\x{AC00}-\x{D7AF}\x{1100}-\x{11FF}]/u
  @han_re ~r/\p{Han}/u
  @latin_re ~r/[A-Za-z]/
  @wider_locale_history_limit 60

  defstruct personal?: false,
            group_id: nil,
            home: nil,
            timezone: "Etc/UTC",
            locale: nil,
            identity: %{},
            known: [],
            active_home_keys: MapSet.new(),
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
          group_id: String.t() | nil,
          home: String.t() | nil,
          timezone: String.t(),
          locale: String.t() | nil,
          identity: map(),
          known: [map()],
          active_home_keys: MapSet.t(),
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
    active_home_keys = active_home_notify_keys(conversation, profile.user_id)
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
      group_id: ctx[:group_id],
      home: home,
      timezone: profile.timezone || "Etc/UTC",
      locale: Comma.Accounts.locale(profile.user_id),
      identity: identity,
      known: known,
      active_home_keys: active_home_keys,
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
      locale: resolve_home_locale(owner_ctx.group_id, owner_ctx.home, history, owner_ctx.locale),
      statements: owner_ctx.statements,
      standing_memory: owner_ctx.standing_memory,
      known: owner_ctx.known,
      active_home_keys: owner_ctx.active_home_keys,
      notebook: owner_ctx.notebook,
      identity: owner_ctx.identity,
      worker_anchors: owner_ctx.worker_anchors,
      github_anchors: owner_ctx.github_anchors,
      healthy_github_source_ids: owner_ctx.healthy_github_source_ids,
      resolved_alert_anchors: owner_ctx.resolved_alert_anchors,
      recent_consents: owner_ctx.recent_consents
    }
  end

  @doc """
  Resolves the owner's effective Home locale from `history` first; when the
  short `history` window contains no typed owner message, performs one wider
  bounded Home page lookup (`limit: #{@wider_locale_history_limit}`) before
  falling back to `fallback_locale`.
  """
  @spec resolve_home_locale(
          String.t() | nil,
          String.t() | nil,
          term(),
          String.t() | nil,
          keyword()
        ) :: String.t() | nil
  def resolve_home_locale(group_id, home, history, fallback_locale, opts \\ []) do
    case effective_locale(history, nil) do
      inferred when is_binary(inferred) and inferred != "" ->
        inferred

      _ ->
        if is_binary(group_id) and group_id != "" and is_binary(home) and home != "" do
          page_fn =
            Keyword.get(
              opts,
              :page_fn,
              &SalixIM.Conversations.list_group_conversation_message_page/3
            )

          try do
            case page_fn.(group_id, home, limit: @wider_locale_history_limit) do
              {:ok, %{"messages" => wider_messages}} when is_list(wider_messages) ->
                effective_locale(wider_messages, fallback_locale)

              _ ->
                fallback_locale
            end
          rescue
            _ -> fallback_locale
          end
        else
          fallback_locale
        end
    end
  end

  @doc """
  Resolves the effective locale for proactive messages from the owner's most
  recent typed message in Home `history`, falling back to `fallback_locale`
  when no typed owner message with recognizable script is found.
  """
  @spec effective_locale(term(), String.t() | nil) :: String.t() | nil
  def effective_locale(history, fallback_locale) when is_list(history) do
    history
    |> Enum.reverse()
    |> Enum.find_value(fallback_locale, &infer_owner_message_locale/1)
  end

  def effective_locale(_history, fallback_locale), do: fallback_locale

  defp infer_owner_message_locale(message) when is_map(message) do
    if owner_typed_message?(message) do
      text =
        message
        |> extract_history_text()
        |> String.replace(@fenced_code_re, " ")
        |> String.replace(@inline_code_re, " ")
        |> String.replace(@url_strip_re, " ")
        |> strip_bare_code_lines()
        |> String.trim()

      cond do
        text == "" -> nil
        Regex.match?(@kana_re, text) or Regex.match?(@hangul_re, text) -> nil
        Regex.match?(@han_re, text) -> "zh-CN"
        Regex.match?(@latin_re, text) -> "en"
        true -> nil
      end
    end
  end

  defp infer_owner_message_locale(_), do: nil

  defp strip_bare_code_lines(text) do
    text
    |> String.split(~r/\r?\n/u)
    |> Enum.reject(fn line ->
      not Regex.match?(@han_re, line) and Regex.match?(@bare_code_line_re, line)
    end)
    |> Enum.join("\n")
  end

  defp owner_typed_message?(message) do
    kind = Map.get(message, "kind") || Map.get(message, :kind)
    actor_type = Map.get(message, "actor_type") || Map.get(message, :actor_type)
    role = Map.get(message, "role") || Map.get(message, :role)
    from = Map.get(message, "from") || Map.get(message, :from)
    meta = Map.get(message, "metadata") || Map.get(message, :metadata) || %{}
    content = Map.get(message, "content") || Map.get(message, :content)
    request_identity = Map.get(message, "request_identity") || Map.get(message, :request_identity)

    kind_ok? = is_nil(kind) or kind == "message"

    user_actor? =
      actor_type == "user" or
        (is_nil(actor_type) and (role == "user" or from in ["user", "member"]))

    question_answer_content? =
      is_list(content) and
        Enum.any?(content, fn block ->
          is_map(block) and
            (block["type"] == "question_answer" or block[:type] == "question_answer")
        end)

    question_answer_req? =
      is_binary(request_identity) and
        String.starts_with?(request_identity, "client_request:question-answer:")

    non_typed_meta? =
      is_map(meta) and
        (meta["context_only"] == true or
           meta["proactive_direct"] == true or
           meta["silent_question_answer"] == true or
           meta[:silent_question_answer] == true or
           not is_nil(meta["card_action"]) or
           not is_nil(meta["question_response"]))

    kind_ok? and user_actor? and not question_answer_content? and not question_answer_req? and
      not non_typed_meta?
  end

  defp extract_history_text(message) do
    content = Map.get(message, "content") || Map.get(message, :content)

    cond do
      is_list(content) ->
        content
        |> Enum.filter(fn block ->
          is_map(block) and (block["type"] == "text" or block[:type] == "text")
        end)
        |> Enum.map_join("\n", fn block ->
          block["text"] || block[:text] || ""
        end)

      is_binary(content) ->
        content

      is_binary(Map.get(message, "text")) ->
        Map.get(message, "text")

      is_binary(Map.get(message, :text)) ->
        Map.get(message, :text)

      true ->
        ""
    end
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

  @doc """
  Read-only cloud background slice (portrait highlights + active standing
  memory, strictly bounded to <= #{@max_tr_background_bytes} encoded JSON bytes)
  for desktop T/R evaluation and drafting.

  Makes zero third-party provider calls (reads only local/workspace portrait
  and standing memory, both fail-open) and never writes back to cloud or
  portrait.
  """
  @spec tr_owner_background(map(), map(), map(), DateTime.t()) :: map()
  def tr_owner_background(workspace, ctx, profile, %DateTime{} = at)
      when is_map(workspace) and is_map(ctx) and is_map(profile) do
    portrait =
      workspace
      |> safe_portrait_view()
      |> bound_json_bytes(@max_tr_portrait_bytes)

    personal? = ProactiveOwner.single_owner_workspace?(workspace, Map.get(profile, :user_id))

    {standing_raw, _status} =
      load_standing_memory(workspace, ctx, profile, personal?, at)

    standing_memory =
      standing_raw
      |> Enum.map(&Map.take(&1, ["kind", "text"]))
      |> bound_json_bytes(@max_tr_standing_memory_bytes)

    raw_bg =
      %{}
      |> then(&if(portrait != [], do: Map.put(&1, "portrait", portrait), else: &1))
      |> then(
        &if(standing_memory != [], do: Map.put(&1, "standing_memory", standing_memory), else: &1)
      )

    trim_owner_background(raw_bg, @max_tr_background_bytes)
  end

  def tr_owner_background(_workspace, _ctx, _profile, _at), do: %{}

  @doc """
  Attaches optional `owner_background` from `bg_or_read` to `payload` under
  `key` strictly within the remaining JSON byte budget of `max_bytes`.
  Trims or omits background so primary evidence is never dropped and a valid
  primary payload never overflows.
  """
  @spec attach_owner_background(map(), map(), pos_integer(), String.t()) :: map()
  def attach_owner_background(payload, bg_or_read, max_bytes, key \\ "ownerBackground")
      when is_map(payload) and is_integer(max_bytes) and max_bytes > 0 do
    bg = extract_owner_background(bg_or_read)

    if is_map(bg) and map_size(bg) > 0 do
      candidate = Map.put(payload, key, bg)

      if byte_size(Jason.encode!(candidate)) <= max_bytes do
        candidate
      else
        base_bytes = byte_size(Jason.encode!(payload))
        # Account for `"key":` wrapper overhead when inserted into existing JSON object.
        wrapper_overhead = byte_size(Jason.encode!(%{key => %{}})) - 2
        remaining = max_bytes - base_bytes - wrapper_overhead

        if remaining > 24 do
          trimmed = trim_owner_background(bg, remaining)

          if map_size(trimmed) > 0 do
            fitted = Map.put(payload, key, trimmed)
            if byte_size(Jason.encode!(fitted)) <= max_bytes, do: fitted, else: payload
          else
            payload
          end
        else
          payload
        end
      end
    else
      payload
    end
  end

  defp extract_owner_background(%{"owner_background" => %{} = bg}), do: bg

  defp extract_owner_background(%{} = bg) do
    if is_list(bg["portrait"]) or is_list(bg["standing_memory"]), do: bg, else: nil
  end

  defp extract_owner_background(_), do: nil

  defp safe_portrait_view(workspace) do
    workspace
    |> MemberPortrait.statements()
    |> MemberPortrait.view()
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.map(&String.trim/1)
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp trim_owner_background(%{} = bg, max_bytes) when max_bytes > 2 do
    if byte_size(Jason.encode!(bg)) <= max_bytes do
      bg
    else
      portrait = List.wrap(bg["portrait"])
      standing = List.wrap(bg["standing_memory"])
      half = max(div(max_bytes - 48, 2), 0)

      fitted_portrait = bound_json_bytes(portrait, half)
      after_portrait = if(fitted_portrait != [], do: %{"portrait" => fitted_portrait}, else: %{})
      rem_for_standing = max(max_bytes - byte_size(Jason.encode!(after_portrait)) - 28, 0)
      fitted_standing = bound_json_bytes(standing, rem_for_standing)

      result =
        if fitted_standing != [],
          do: Map.put(after_portrait, "standing_memory", fitted_standing),
          else: after_portrait

      if byte_size(Jason.encode!(result)) <= max_bytes, do: result, else: %{}
    end
  end

  defp trim_owner_background(_bg, _max_bytes), do: %{}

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

  defp active_home_notify_keys(conversation, owner)
       when is_map(conversation) and is_binary(owner) do
    conversation
    |> SalixIM.MailInteraction.entries()
    |> Enum.reduce(MapSet.new(), fn {key, value}, acc ->
      if is_map(value) and value["owner_id"] == owner and value["state"] == "active" and
           get_in(value, ["decision", "decision"]) == "notify" and
           not (value["account_id"] == "routine" and value["thread_id"] == "briefing") do
        MapSet.put(acc, key)
      else
        acc
      end
    end)
  end

  defp active_home_notify_keys(_conversation, _owner), do: MapSet.new()

  defp non_empty_string?(v), do: is_binary(v) and String.trim(v) != ""
end
