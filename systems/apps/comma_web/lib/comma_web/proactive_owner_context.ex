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
  @max_desktop_focus_items 8
  @max_desktop_focus_bytes 1_200
  @desktop_focus_explicit_statuses ~w(accepted_task draft_steered dismissed)
  @desktop_focus_accepted_window_ms 72 * 3_600_000
  @desktop_focus_dismissed_window_ms 24 * 3_600_000
  @desktop_focus_title_max_bytes 120
  @desktop_focus_url_max_bytes 512
  @desktop_focus_remote_anchors ~w(slack github github_run linear feishu lark gmail outlook)
  @desktop_focus_https_re ~r/https:\/\/[A-Za-z0-9._~:\/?#\[\]@!$&'()*+,;=%-]+/i
  @desktop_focus_any_scheme_re ~r/[A-Za-z][A-Za-z0-9+.-]{1,20}:\/\//
  @desktop_focus_bare_uri_re ~r/(?<![A-Za-z0-9+.-])(?:mailto|file|javascript|data|blob|about|tel|urn|view-source|chrome|edge|sms|facetime|itms|vscode|cursor|obsidian):[^\s]/iu
  @desktop_focus_tilde_path_re ~r/(?<![A-Za-z0-9._-])~\/[^\s]*/u
  @desktop_focus_win_path_re ~r/(?<![A-Za-z0-9._-])[A-Za-z]:[\\\/][^\s]*/u
  @desktop_focus_unc_path_re ~r/(?<![A-Za-z0-9._-])\\\\[^\s\\]+\\[^\s]*/u
  @desktop_focus_unix_root_path_re ~r/(?<![A-Za-z0-9._-])\/(?:Users|home|tmp|var|etc|opt|private|Volumes|data|root|mnt|srv|proc|sys|dev|Library|Applications|System|Desktop|Documents|Downloads)(?:\/|\b)/iu
  @desktop_focus_unix_multi_path_re ~r/(?<![A-Za-z0-9._-])\/[A-Za-z0-9._-]+\/[A-Za-z0-9._\/-]+/u
  @desktop_focus_url_ws_ctrl_re ~r/[\s\x00-\x1F\x7F]/u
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
            card_feedback: %{},
            statements: [],
            closed_statements: [],
            standing_memory: [],
            desktop_focus: [],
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
          card_feedback: map(),
          statements: [map()],
          closed_statements: [map()],
          standing_memory: [map()],
          desktop_focus: [map()],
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
            optional(:standing_memory) => source_status(),
            optional(:desktop_focus) => source_status()
          }
        }

  @doc "Loads all read-only owner context for one screening pass."
  @spec load(map(), map(), String.t(), map(), map(), DateTime.t(), keyword()) :: t()
  def load(workspace, ctx, home, profile, conversation, %DateTime{} = at, opts \\ []) do
    personal? = ProactiveOwner.single_owner_workspace?(workspace, profile.user_id)
    known = ProactiveCheck.matters(conversation, profile.user_id, at)
    active_home_keys = active_home_notify_keys(conversation, profile.user_id)
    statements = MemberPortrait.statements(workspace)
    closed_statements = CommaWeb.StandingMemoryAdapter.closed_portrait_statements(workspace)

    card_feedback =
      if personal? do
        conversation
        |> SalixIM.MailInteraction.card_feedback(
          profile.user_id,
          DateTime.to_unix(at, :millisecond)
        )
        |> Map.new(&{&1["key"], Map.take(&1, ~w(action at observation url_digest))})
      else
        %{}
      end

    {desktop_focus, desktop_focus_status} =
      load_desktop_focus(workspace, profile.user_id, conversation, profile, at, opts)

    notebook =
      ProactiveNotebook.context(workspace, profile.user_id, ctx.agent_id, %{
        ctx: ctx,
        home: home,
        conversation: conversation,
        profile: profile,
        portrait: statements,
        desktop_focus: desktop_focus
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
      standing_memory: standing_memory_status,
      desktop_focus: desktop_focus_status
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
      card_feedback: card_feedback,
      statements: statements,
      closed_statements: closed_statements,
      standing_memory: standing_memory,
      desktop_focus: desktop_focus,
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
      closed_statements: owner_ctx.closed_statements,
      standing_memory: owner_ctx.standing_memory,
      desktop_focus: owner_ctx.desktop_focus,
      known: owner_ctx.known,
      active_home_keys: owner_ctx.active_home_keys,
      card_feedback: owner_ctx.card_feedback,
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
  Read-only projection of the owner's recent desktop collaboration focus
  (active remote drafts, 72h accepted desktop tasks, and 24h explicit
  dismissals) for cloud screening and `/Comma/Notebook.md`.

  Strictly fail-closed on multi-member workspaces, missing profiles, or DB
  errors, and excludes local notes (`desktop_note`), `notion`, `drive`,
  non-`https://` URLs, revoked sources/toolkits, muted scopes, draft bodies,
  and artifact bytes.
  """
  @spec desktop_focus(map(), String.t(), map(), map() | nil, DateTime.t(), keyword()) :: [map()]
  def desktop_focus(
        workspace,
        owner,
        conversation,
        profile,
        at \\ SystemsClock.utc_now(),
        opts \\ []
      ) do
    {entries, _status} = load_desktop_focus(workspace, owner, conversation, profile, at, opts)
    entries
  end

  @doc false
  def project_desktop_focus(
        tr_entries,
        readable_drafts,
        owner,
        profile,
        conversation,
        at,
        opts \\ []
      )

  def project_desktop_focus(
        tr_entries,
        readable_drafts,
        owner,
        profile,
        conversation,
        %DateTime{} = at,
        opts
      )
      when is_map(tr_entries) and is_list(readable_drafts) and is_binary(owner) and
             is_map(profile) and is_map(conversation) and is_list(opts) do
    statuses_filter = normalize_desktop_focus_statuses(opts)

    if valid_desktop_focus_profile?(profile) and not empty_statuses_filter?(statuses_filter) do
      now_ms = DateTime.to_unix(at, :millisecond)
      max_items = positive_int_opt(opts, :max_items, @max_desktop_focus_items)
      max_bytes = positive_int_opt(opts, :max_bytes, @max_desktop_focus_bytes)

      enabled_sources_by_id =
        case Keyword.fetch(opts, :enabled_source_subjects) do
          {:ok, map} when is_map(map) ->
            map

          _ ->
            case Keyword.get(opts, :workspace) do
              ws when is_map(ws) ->
                resolve_enabled_source_subjects(ws, owner, profile, opts)

              _ ->
                profile_inline_source_subjects(profile)
            end
        end

      enabled_toolkits =
        enabled_sources_by_id
        |> Map.values()
        |> Enum.map(&elem(&1, 0))
        |> MapSet.new()

      scope_rules = SalixIM.MailInteraction.active_scope_rules(conversation, owner, now_ms)

      drafts_by_id =
        Enum.reduce(readable_drafts, %{}, fn row, acc ->
          if is_map(row) and is_binary(Map.get(row, :id)),
            do: Map.put(acc, row.id, row),
            else: acc
        end)

      tr_entries
      |> Enum.reduce([], fn {key, entry}, acc ->
        case project_desktop_focus_entry(
               key,
               entry,
               drafts_by_id,
               owner,
               enabled_toolkits,
               enabled_sources_by_id,
               scope_rules,
               now_ms
             ) do
          nil -> acc
          projected -> [projected | acc]
        end
      end)
      |> Enum.sort_by(fn {sort_ts_ms, key, _item} -> {-sort_ts_ms, key} end)
      |> select_desktop_focus_entries(statuses_filter, max_items, max_bytes)
    else
      []
    end
  end

  def project_desktop_focus(
        _tr_entries,
        _readable_drafts,
        _owner,
        _profile,
        _conversation,
        _at,
        _opts
      ),
      do: []

  defp load_desktop_focus(workspace, owner, conversation, profile, %DateTime{} = at, opts)
       when is_map(workspace) and is_binary(owner) and is_map(conversation) and is_list(opts) do
    if ProactiveOwner.single_owner_workspace?(workspace, owner) and
         valid_desktop_focus_profile?(profile) do
      list_readable_by_ids_fn =
        Keyword.get(opts, :list_readable_by_ids_fn, &Comma.ProactiveDrafts.list_readable_by_ids/4)

      try do
        statuses_filter = normalize_desktop_focus_statuses(opts)
        tr_entries = SalixIM.MailInteraction.tr_entries(conversation)

        if not empty_statuses_filter?(statuses_filter) and
             has_remote_desktop_focus_entries?(tr_entries, owner) do
          now_ms = DateTime.to_unix(at, :millisecond)

          enabled_sources_by_id =
            resolve_enabled_source_subjects(workspace, owner, profile, opts)

          enabled_toolkits =
            enabled_sources_by_id
            |> Map.values()
            |> Enum.map(&elem(&1, 0))
            |> MapSet.new()

          scope_rules = SalixIM.MailInteraction.active_scope_rules(conversation, owner, now_ms)

          candidate_draft_ids =
            collect_candidate_draft_ids(
              tr_entries,
              owner,
              enabled_toolkits,
              scope_rules,
              candidate_draft_mode(statuses_filter)
            )

          readable_drafts =
            if candidate_draft_ids == [] do
              []
            else
              list_readable_by_ids_fn.(owner, workspace["id"], candidate_draft_ids, at)
            end

          project_opts =
            opts
            |> Keyword.take([:statuses, :max_items, :max_bytes])
            |> Keyword.put(:enabled_source_subjects, enabled_sources_by_id)

          projected =
            project_desktop_focus(
              tr_entries,
              readable_drafts,
              owner,
              profile,
              conversation,
              at,
              project_opts
            )

          {projected, {:ok, length(projected)}}
        else
          {[], {:ok, 0}}
        end
      rescue
        _ -> {[], {:error, :desktop_focus_unavailable}}
      catch
        :exit, _ -> {[], {:error, :desktop_focus_unavailable}}
      end
    else
      {[], :skipped}
    end
  end

  defp load_desktop_focus(_workspace, _owner, _conversation, _profile, _at, _opts),
    do: {[], :skipped}

  defp normalize_desktop_focus_statuses(opts) do
    case Keyword.fetch(opts, :statuses) do
      :error ->
        :all

      {:ok, nil} ->
        :all

      {:ok, statuses} when is_list(statuses) ->
        {:only, statuses |> Enum.filter(&(is_binary(&1) and &1 != "")) |> MapSet.new()}

      {:ok, _malformed} ->
        {:only, MapSet.new()}
    end
  end

  defp empty_statuses_filter?({:only, allowed}), do: MapSet.size(allowed) == 0
  defp empty_statuses_filter?(_), do: false

  defp select_desktop_focus_entries(sorted_tuples, :all, max_items, max_bytes) do
    fittable = Enum.filter(sorted_tuples, &tuples_fit_json_bytes?([&1], max_bytes))

    {explicit, passive} =
      Enum.split_with(fittable, fn {_ts, _key, item} ->
        item["status"] in @desktop_focus_explicit_statuses
      end)

    if explicit == [] or passive == [] do
      fittable
      |> Enum.map(&elem(&1, 2))
      |> Enum.take(max_items)
      |> bound_json_bytes(max_bytes)
    else
      explicit_cap = max(div(max_items, 2), 1)
      explicit_byte_reserve = div(max_bytes * 2, 3)

      # Step 1: guarantee newest fittable explicit feedback; when max_items >= 2,
      # also lock the newest passive draft that can coexist with it within max_bytes.
      [e_first | rest_explicit] = explicit

      {selected_base, rest_passive} =
        if max_items >= 2 do
          case take_first_fitting(passive, [e_first], max_bytes) do
            {p_first, remaining_passive} -> {[p_first, e_first], remaining_passive}
            :none -> {[e_first], passive}
          end
        else
          {[e_first], passive}
        end

      # Step 2 (Pass 1): fill additional explicit feedback up to explicit_cap and
      # explicit_byte_reserve (on the explicit subset) while staying within total max_bytes.
      {selected_after_explicit, _selected_explicit, remaining_explicit} =
        Enum.reduce(rest_explicit, {selected_base, [e_first], []}, fn tuple,
                                                                      {sel, sel_exp, rem_exp} ->
          if length(sel_exp) < explicit_cap and
               length(sel) < max_items and
               tuples_fit_json_bytes?([tuple | sel_exp], explicit_byte_reserve) and
               tuples_fit_json_bytes?([tuple | sel], max_bytes) do
            {[tuple | sel], [tuple | sel_exp], rem_exp}
          else
            {sel, sel_exp, [tuple | rem_exp]}
          end
        end)

      # Step 3 (Pass 2): fill remaining capacity with newest fittable passive drafts.
      {selected_after_passive, remaining_passive} =
        Enum.reduce(rest_passive, {selected_after_explicit, []}, fn tuple, {sel, rem_pas} ->
          if length(sel) < max_items and tuples_fit_json_bytes?([tuple | sel], max_bytes) do
            {[tuple | sel], rem_pas}
          else
            {sel, [tuple | rem_pas]}
          end
        end)

      # Step 4 (Pass 3): backfill any remaining slots/bytes in recency order across unselected entries.
      selected =
        if length(selected_after_passive) < max_items do
          (Enum.reverse(remaining_explicit) ++ Enum.reverse(remaining_passive))
          |> Enum.sort_by(fn {sort_ts_ms, key, _item} -> {-sort_ts_ms, key} end)
          |> Enum.reduce_while(selected_after_passive, fn tuple, acc ->
            cond do
              length(acc) >= max_items ->
                {:halt, acc}

              tuples_fit_json_bytes?([tuple | acc], max_bytes) ->
                {:cont, [tuple | acc]}

              true ->
                {:cont, acc}
            end
          end)
        else
          selected_after_passive
        end

      selected
      |> Enum.sort_by(fn {sort_ts_ms, key, _item} -> {-sort_ts_ms, key} end)
      |> Enum.map(&elem(&1, 2))
    end
  end

  defp select_desktop_focus_entries(sorted_tuples, {:only, allowed}, max_items, max_bytes) do
    sorted_tuples
    |> Enum.map(&elem(&1, 2))
    |> Enum.filter(&MapSet.member?(allowed, &1["status"]))
    |> Enum.take(max_items)
    |> bound_json_bytes(max_bytes)
  end

  defp take_first_fitting(entries, existing, max_bytes) do
    take_first_fitting(entries, existing, max_bytes, [])
  end

  defp take_first_fitting([], _existing, _max_bytes, _skipped_rev), do: :none

  defp take_first_fitting([tuple | rest], existing, max_bytes, skipped_rev) do
    if tuples_fit_json_bytes?([tuple | existing], max_bytes) do
      {tuple, Enum.reverse(skipped_rev, rest)}
    else
      take_first_fitting(rest, existing, max_bytes, [tuple | skipped_rev])
    end
  end

  defp tuples_fit_json_bytes?(tuples, max_bytes) do
    byte_size(Jason.encode!(Enum.map(tuples, &elem(&1, 2)))) <= max_bytes
  end

  defp positive_int_opt(opts, key, default) do
    case Keyword.get(opts, key) do
      n when is_integer(n) and n > 0 -> n
      _ -> default
    end
  end

  defp candidate_draft_mode(:all), do: :all

  defp candidate_draft_mode({:only, allowed}) do
    cond do
      MapSet.member?(allowed, "draft_ready") -> :all
      MapSet.member?(allowed, "draft_steered") -> :steered_only
      true -> :none
    end
  end

  defp has_remote_desktop_focus_entries?(tr_entries, owner) when is_map(tr_entries) do
    Enum.any?(tr_entries, fn {_key, entry} ->
      is_map(entry) and entry["owner_id"] == owner and
        desktop_focus_anchor_type(get_in(entry, ["tr", "anchor"])) in @desktop_focus_remote_anchors
    end)
  end

  defp collect_candidate_draft_ids(_tr_entries, _owner, _enabled_toolkits, _scope_rules, :none),
    do: []

  defp collect_candidate_draft_ids(tr_entries, owner, enabled_toolkits, scope_rules, draft_mode) do
    tr_entries
    |> Enum.reduce([], fn {_key, entry}, acc ->
      with true <- is_map(entry) and entry["owner_id"] == owner,
           anchor_type when anchor_type in @desktop_focus_remote_anchors <-
             desktop_focus_anchor_type(get_in(entry, ["tr", "anchor"])),
           toolkit = CommaWeb.ProactiveAnchorRead.toolkit(anchor_type),
           true <- MapSet.member?(enabled_toolkits, toolkit),
           url when is_binary(url) <- valid_desktop_focus_url(entry["source_url"]),
           false <- desktop_focus_muted?(entry, scope_rules),
           view = SalixIM.MailInteraction.tr_view(entry),
           true <- not view["accepted"] and not view["dismissed"],
           true <-
             draft_mode == :all or is_integer(get_in(entry, ["tr", "draft", "steered_rev"])),
           draft_id when is_binary(draft_id) and draft_id != "" <-
             get_in(entry, ["tr", "draft", "draft_id"]) do
        [draft_id | acc]
      else
        _ -> acc
      end
    end)
    |> Enum.uniq()
  end

  defp valid_desktop_focus_profile?(profile) when is_map(profile) do
    id = Map.get(profile, :id)
    is_binary(id) and id != "" and is_list(Map.get(profile, :sources))
  end

  defp valid_desktop_focus_profile?(_profile), do: false

  defp resolve_enabled_source_subjects(workspace, owner, profile, opts) do
    resolver = Keyword.get(opts, :resolve_source_subject_fn, &default_resolve_source_subject/3)
    allowed_ids = allowed_profile_source_ids(profile)

    profile
    |> Map.get(:sources, [])
    |> List.wrap()
    |> Enum.reduce(%{}, fn
      %{"enabled" => true, "connectionId" => id} = src, acc when is_binary(id) and id != "" ->
        tk = src["toolkit"] || src["appId"]

        if is_binary(tk) and tk != "" and
             (is_nil(allowed_ids) or MapSet.member?(allowed_ids, id)) do
          case resolver.(workspace, owner, src) do
            {:ok, subj} when is_binary(subj) and subj != "" ->
              Map.put(acc, id, {tk, subj})

            subj when is_binary(subj) and subj != "" ->
              Map.put(acc, id, {tk, subj})

            _ ->
              acc
          end
        else
          acc
        end

      _, acc ->
        acc
    end)
  end

  defp default_resolve_source_subject(
         workspace,
         owner,
         %{"kind" => "composio", "toolkit" => tk} = src
       )
       when is_binary(tk) and tk != "" do
    with {:ok, identity} <-
           CommaWeb.RecommendationComposioMemberSource.mail_identity(workspace, owner, src),
         subj when is_binary(subj) and subj != "" <-
           Comma.ProactiveRootIdentity.subject(tk, identity) do
      {:ok, subj}
    else
      _ -> :error
    end
  end

  defp default_resolve_source_subject(
         workspace,
         owner,
         %{"kind" => "managed_oauth", "appId" => tk} = src
       )
       when is_binary(tk) and tk != "" do
    with {:ok, identity} <- CommaWeb.RecommendationMemberIdentity.resolve(workspace, owner, src),
         subj when is_binary(subj) and subj != "" <-
           Comma.ProactiveRootIdentity.subject(tk, identity) do
      {:ok, subj}
    else
      _ -> :error
    end
  end

  defp default_resolve_source_subject(_workspace, _owner, _src), do: :error

  defp profile_inline_source_subjects(profile) when is_map(profile) do
    allowed_ids = allowed_profile_source_ids(profile)

    profile
    |> Map.get(:sources, [])
    |> List.wrap()
    |> Enum.reduce(%{}, fn
      %{"enabled" => true, "connectionId" => id} = src, acc when is_binary(id) and id != "" ->
        tk = src["toolkit"] || src["appId"]
        subj = src["subject"] || src["account_subject"]

        if is_binary(tk) and tk != "" and is_binary(subj) and subj != "" and
             (is_nil(allowed_ids) or MapSet.member?(allowed_ids, id)) do
          Map.put(acc, id, {tk, subj})
        else
          acc
        end

      _, acc ->
        acc
    end)
  end

  defp allowed_profile_source_ids(%Comma.Data.RecommendationProfile{} = profile) do
    profile |> MemberSourceItems.enabled_source_ids() |> MapSet.new()
  end

  defp allowed_profile_source_ids(_profile), do: nil

  defp source_refs_authorized?(refs, root_toolkit, enabled_sources_by_id, incomplete? \\ false)

  defp source_refs_authorized?(_refs, _root_toolkit, _enabled_sources_by_id, true), do: false

  defp source_refs_authorized?(refs, root_toolkit, enabled_sources_by_id, false)
       when is_list(refs) and refs != [] and is_binary(root_toolkit) do
    all_valid? =
      Enum.all?(refs, fn
        %{"id" => id, "toolkit" => tk, "subject" => subj}
        when is_binary(id) and is_binary(tk) and is_binary(subj) ->
          id != "" and tk != "" and subj != "" and
            id != "desktop_note" and tk != "desktop_note" and subj != "desktop_note" and
            Map.get(enabled_sources_by_id, id) == {tk, subj}

        _ ->
          false
      end)

    all_valid? and Enum.any?(refs, &(&1["toolkit"] == root_toolkit))
  end

  defp source_refs_authorized?(_refs, _root_toolkit, _enabled_sources_by_id, _incomplete?),
    do: false

  defp project_desktop_focus_entry(
         key,
         entry,
         drafts_by_id,
         owner,
         enabled_toolkits,
         enabled_sources_by_id,
         scope_rules,
         now_ms
       )
       when is_binary(key) and is_map(entry) do
    with true <- entry["owner_id"] == owner,
         anchor_type when anchor_type in @desktop_focus_remote_anchors <-
           desktop_focus_anchor_type(get_in(entry, ["tr", "anchor"])),
         toolkit = CommaWeb.ProactiveAnchorRead.toolkit(anchor_type),
         true <- MapSet.member?(enabled_toolkits, toolkit),
         url when is_binary(url) <- valid_desktop_focus_url(entry["source_url"]),
         false <- desktop_focus_muted?(entry, scope_rules),
         {status, clean_title, ts_ms, kind} <-
           classify_desktop_focus_state(
             entry,
             toolkit,
             drafts_by_id,
             enabled_sources_by_id,
             now_ms
           ) do
      item =
        %{
          "status" => status,
          "title" => clean_title,
          "url" => url,
          "toolkit" => toolkit,
          "updatedAt" => ts_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
        }
        |> then(fn map ->
          if is_binary(kind) and kind != "", do: Map.put(map, "kind", kind), else: map
        end)

      {ts_ms, key, item}
    else
      _ -> nil
    end
  end

  defp project_desktop_focus_entry(
         _key,
         _entry,
         _drafts_by_id,
         _owner,
         _enabled_toolkits,
         _enabled_sources_by_id,
         _scope_rules,
         _now_ms
       ),
       do: nil

  defp desktop_focus_anchor_type(anchor) when is_binary(anchor) do
    case String.split(anchor, ":", parts: 2) do
      [type, rest] when rest != "" -> type
      _ -> nil
    end
  end

  defp desktop_focus_anchor_type(_anchor), do: nil

  defp valid_desktop_focus_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    cond do
      trimmed == "" or byte_size(trimmed) > @desktop_focus_url_max_bytes ->
        nil

      Regex.match?(@desktop_focus_url_ws_ctrl_re, trimmed) ->
        nil

      true ->
        case URI.parse(trimmed) do
          %URI{scheme: "https", host: host, userinfo: nil}
          when is_binary(host) and host != "" ->
            trimmed

          _ ->
            nil
        end
    end
  end

  defp valid_desktop_focus_url(_url), do: nil

  defp desktop_focus_muted?(entry, scope_rules)
       when is_map(scope_rules) and map_size(scope_rules) > 0 do
    case SalixIM.ProactiveScope.key_from_entry(entry) do
      scope_key when is_binary(scope_key) ->
        match?(%{"mode" => "muted"}, Map.get(scope_rules, scope_key))

      _ ->
        case get_in(entry, ["tr", "anchor"]) do
          "feishu:oc_" <> rest when rest != "" ->
            match?(%{"mode" => "muted"}, Map.get(scope_rules, "feishu_chat:oc_" <> rest))

          "lark:oc_" <> rest when rest != "" ->
            match?(%{"mode" => "muted"}, Map.get(scope_rules, "lark_chat:oc_" <> rest))

          _ ->
            false
        end
    end
  end

  defp desktop_focus_muted?(_entry, _scope_rules), do: false

  defp classify_desktop_focus_state(
         entry,
         toolkit,
         drafts_by_id,
         enabled_sources_by_id,
         now_ms
       ) do
    view = SalixIM.MailInteraction.tr_view(entry) || %{}
    epoch = entry["message_id"]
    tr = entry["tr"] || %{}
    receipt = entry["acceptance_receipt"]

    cond do
      not view["accepted"] and not view["dismissed"] ->
        classify_desktop_focus_draft(
          entry,
          tr,
          epoch,
          toolkit,
          drafts_by_id,
          enabled_sources_by_id,
          now_ms
        )

      view["accepted"] == true and is_binary(entry["task_id"]) and
        String.trim(entry["task_id"]) != "" and is_map(receipt) and
        not is_nil(epoch) and receipt["intent_epoch"] == epoch and
        is_integer(receipt["at"]) and now_ms - receipt["at"] >= 0 and
        now_ms - receipt["at"] <= @desktop_focus_accepted_window_ms and
          source_refs_authorized?(
            tr["source_refs"],
            toolkit,
            enabled_sources_by_id,
            tr["source_refs_incomplete"] == true
          ) ->
        with title when is_binary(title) <- clean_desktop_focus_title(entry["subject"]) do
          {"accepted_task", title, receipt["at"], nil}
        else
          _ -> nil
        end

      not view["accepted"] and not is_nil(epoch) and tr["dismissed"] == epoch and
        tr["saved"] != epoch and is_integer(entry["dismissed_at"]) and
        now_ms - entry["dismissed_at"] >= 0 and
        now_ms - entry["dismissed_at"] <= @desktop_focus_dismissed_window_ms and
          source_refs_authorized?(
            tr["source_refs"],
            toolkit,
            enabled_sources_by_id,
            tr["source_refs_incomplete"] == true
          ) ->
        with title when is_binary(title) <- clean_desktop_focus_title(entry["subject"]) do
          {"dismissed", title, entry["dismissed_at"], nil}
        else
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp classify_desktop_focus_draft(
         entry,
         tr,
         epoch,
         toolkit,
         drafts_by_id,
         enabled_sources_by_id,
         now_ms
       ) do
    with draft_id when is_binary(draft_id) <- get_in(tr, ["draft", "draft_id"]),
         %{} = row <- Map.get(drafts_by_id, draft_id),
         true <- Map.get(row, :id) == draft_id,
         true <- Map.get(row, :root_key) == entry["thread_id"],
         true <- not is_nil(epoch) and Map.get(row, :intent_epoch) == epoch,
         contributing_refs = contributing_sources_to_refs(Map.get(row, :contributing_sources)),
         true <- source_refs_authorized?(contributing_refs, toolkit, enabled_sources_by_id),
         true <-
           source_refs_authorized?(
             tr["source_refs"],
             toolkit,
             enabled_sources_by_id,
             tr["source_refs_incomplete"] == true
           ),
         ts_ms when is_integer(ts_ms) and ts_ms <= now_ms <- entry["changed_at"],
         title when is_binary(title) <- resolve_draft_focus_title(row, entry) do
      steered_rev = get_in(tr, ["draft", "steered_rev"])
      row_rev = Map.get(row, :draft_rev)

      status =
        if is_integer(steered_rev) and is_integer(row_rev) and row_rev >= steered_rev,
          do: "draft_steered",
          else: "draft_ready"

      {status, title, ts_ms, Map.get(row, :artifact_kind)}
    else
      _ -> nil
    end
  end

  defp contributing_sources_to_refs(sources) when is_list(sources) do
    Enum.map(sources, fn
      %{"source_id" => id, "toolkit" => tk, "account_subject" => subj} ->
        %{"id" => id, "toolkit" => tk, "subject" => subj}

      other ->
        other
    end)
  end

  defp contributing_sources_to_refs(_sources), do: []

  defp resolve_draft_focus_title(row, entry) do
    case Map.get(row, :title) do
      t when is_binary(t) ->
        if String.trim(t) == "",
          do: clean_desktop_focus_title(entry["subject"]),
          else: clean_desktop_focus_title(t)

      _ ->
        clean_desktop_focus_title(entry["subject"])
    end
  end

  defp clean_desktop_focus_title(title) when is_binary(title) do
    if String.valid?(title) do
      trimmed =
        title
        |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()

      cond do
        trimmed == "" ->
          nil

        unsafe_desktop_focus_title?(trimmed) ->
          nil

        true ->
          Comma.ProactiveText.slice_utf8(trimmed, @desktop_focus_title_max_bytes)
      end
    else
      nil
    end
  end

  defp clean_desktop_focus_title(_title), do: nil

  defp unsafe_desktop_focus_title?(title) do
    probe = Regex.replace(@desktop_focus_https_re, title, " ")

    Regex.match?(@desktop_focus_any_scheme_re, probe) or
      Regex.match?(@desktop_focus_bare_uri_re, probe) or
      Regex.match?(@desktop_focus_tilde_path_re, probe) or
      Regex.match?(@desktop_focus_win_path_re, probe) or
      Regex.match?(@desktop_focus_unc_path_re, probe) or
      Regex.match?(@desktop_focus_unix_root_path_re, probe) or
      Regex.match?(@desktop_focus_unix_multi_path_re, probe)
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
