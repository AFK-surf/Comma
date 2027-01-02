defmodule SalixAgent.ToolDisclosure do
  @moduledoc """
  Session-scoped tool disclosure materialization.

  This module materializes the tools that the current role/runtime can use,
  including provider-owned dynamic operations. Prompt visibility, helpability
  and callability are independent axes, and every runtime asks this module
  before exposing or executing a tool.

  MCP operations stay hidden from initial prompts and native tool listings.
  Discover them through `mcp.list`, then read a selected manual with `help`.
  The internal call schema has no catalog-dependent enum. Discovery and help
  do not rewrite the session prefix. Dispatch still checks current authority.
  External runtimes call discovered canonical names through the session tool API.
  """

  alias SalixAgent.{Tools, WorkspacePolicy}

  @hidden "hidden"
  @manual "manual"
  @summary "summary"
  @revision_contract 2

  # The few tools nearly every activation calls show their manual and schema
  # in the prompt, so they need no help round. Every other tool shows one line
  # and is read with `help` before its first call: whole manuals for the ~40
  # most used tools made the Tool Disclosure ~60K characters of a ~130K Router
  # prompt (staging, 2026-11-17).
  # Other IM provider operations (`im_api.*`) are left out: the model finds
  # them with `im.provider_apis_list` and `help`. The Comma reply path,
  # im_api.internal.send_message, stays: most activations send through it.
  # Selection affects presentation only, after session capability filtering.
  @common_tools ~w(
    fs.edit_file
    fs.read_file
    fs.write_file
    help
    im_api.internal.send_message
    web.read_pages
    web.search
  )

  # Core internal Task/Conversation and connected Slack reply/post tools shown as
  # one-line summaries in a Router's initial Tool Disclosure (subject to session
  # connection and permission filtering; unconnected Slack occupies zero slots).
  @router_summary_im_tools ~w(
    im_api.internal.task.create
    im_api.internal.task.list
    im_api.internal.search_conversations
    im_api.internal.read_conversation
    im_api.slack.reply_message
    im_api.slack.post_channel_message
  )

  # High-frequency read-only IM tools shown as one-line summaries for standard
  # Routers and ordinary Workers when the corresponding IM provider is connected
  # and authorized for the session. Unconnected platforms occupy zero slots.
  @standard_im_read_summary_tools ~w(
    im_api.slack.search
    im_api.slack.get_channel_history
    im_api.slack.get_thread_replies
    im_api.slack.list_channels
    im_api.slack.get_user_info
    im_api.slack.message_search
    im_api.feishu.search_messages
    im_api.feishu.get_chat_history
    im_api.feishu.get_thread_replies
    im_api.feishu.list_chats
    im_api.feishu.get_user
    im_api.lark.search_messages
    im_api.lark.get_chat_history
    im_api.lark.get_thread_replies
    im_api.lark.list_chats
    im_api.lark.get_user
    im_api.qq.search_messages
  )

  @doc false
  def standard_im_read_summary_tools, do: @standard_im_read_summary_tools

  # Pre-disclosed only for Worker sessions holding a `triage_investigation` grant.
  # Non-triage tools remain callable and helpable but stay hidden from the
  # initial prompt listing to keep uncached per-batch Triage prompts lean.
  @triage_manual_tools ~w(
    im_api.internal.triage.read_source
    im_api.internal.triage.read_context
    im_api.internal.triage.read_memory
    im_api.internal.triage.complete
  )

  @triage_common_manual_tools ~w(
    help
    im_api.internal.send_message
    web.read_pages
    web.search
  )

  @triage_summary_tools ~w(
    im_api.slack.get_channel_history
    im_api.slack.get_thread_replies
    im_api.slack.get_user_info
    im_api.slack.search
    im_api.slack.message_search
    im_api.internal.station_task.list
  )

  @triage_worker_summary_tools ~w(
    composio.list_connections
    composio.list_tools
    composio.get_tool
    composio.execute
    tool_call.get_result
    tool_call.get_status
    fs.read_file
    fs.list_files
    im.connects_list
    im.provider_apis_list
    mcp.list
    history.search
    history.get
  )

  @internal_controls ~w(wait_for)
  @internal_llm_envelope ~w(call)
  @doc false
  def internal_llm_specs(_role) do
    [
      Tools.call_spec(),
      wait_for_spec(),
      SalixAgent.TurnOutcome.spec()
    ]
  end

  @doc false
  # Dynamic catalogs must not enter the provider's cached tool-schema prefix.
  # Dispatch still checks the current disclosure for every target.
  def internal_llm_specs(role, disclosure) when is_map(disclosure),
    do: internal_llm_specs(role)

  # Only include tools that passed the normal policy and current grant checks.
  # Keep IDs, live app state and provider descriptions out of the cached prefix.
  @quick_cua_tools %{
    "env.computer_use" =>
      "Params: device_id: string, action: get_app_state|actions|list_apps|permissions-status|start|stop, thinking?: string, args?: object, environment?: string. " <>
        "Omit environment for a single computer-use environment. Start with get_app_state and args.app on the physical screen. Follow the returned action help.",
    "device.find_files" =>
      "Search local file metadata by device_id before presenting a file. Ask about ambiguous or truncated matches.",
    "im.connects_list" => "Find the bound voice connect_id if needed.",
    "im_api.voice.present_file" =>
      "Params: connect_id: string (bound voice), device_id: string, path: string (/ or ~/), label?: string. Show a file card. Never upload or open the file locally.",
    "im_api.internal.send_message" =>
      ~s|Params: connect_id: "internal", conversation_id: string (source Task), content: [{"type":"text","text":"..."}]. Use for end_turn.reply.|,
    "env.exec" =>
      "Only run authorized commands on the requested device. Never bypass a denial or force an app into the foreground.",
    "tool_call.get_result" =>
      "Params: exactly one of result_ref: string or tool_call_id: string, offset?: integer >= 0, limit?: integer 1..120000. Continue at result_page.next_offset.",
    "tool_call.get_status" => "Check a tool_call_id when its state is unclear.",
    "tool_call.cancel" => "Cancel a pending operation by tool_call_id when the person stops it.",
    "permission.request" => "Request only the required device permission. Wait for the response.",
    "help" => "Read a listed tool's parameter schema with params.tool."
  }

  @doc false
  def prompt_section(disclosure, runtime_kind \\ :internal)

  def prompt_section(%{"quick_cua" => true} = disclosure, :internal) do
    lines =
      disclosure
      |> listed_tools()
      |> Enum.sort_by(& &1["name"])
      |> Enum.map_join("\n", fn %{"name" => name} ->
        "- #{name}: #{Map.fetch!(@quick_cua_tools, name)}"
      end)

    if lines != "" do
      "## Tool Disclosure\n\nTools with Params need no help call; call them directly.\n\n" <>
        lines
    end
  end

  def prompt_section(nil, _runtime_kind), do: nil

  def prompt_section(disclosure, runtime_kind) when is_map(disclosure) do
    entries =
      disclosure
      |> Map.get("tools")
      |> List.wrap()
      |> Enum.reject(&(&1["prompt_visibility"] == @hidden))

    if entries == [] do
      nil
    else
      has_router_only? = Enum.any?(entries, &(&1["router_only"] == true))
      rendered = render_entries(entries, runtime_kind, strip_router_only_note: has_router_only?)

      router_only_preamble =
        if has_router_only? do
          " Tools marked [router-only] cannot be called by a Worker; call them yourself and pass the result in the Task."
        else
          ""
        end

      """
      ## Tool Disclosure

      #{runtime_call_instruction(runtime_kind)} #{runtime_help_instruction(runtime_kind)}#{router_only_preamble}

      #{rendered}
      """
      |> String.trim()
    end
  end

  def prompt_section(_disclosure, _runtime_kind), do: nil

  @doc """
  Renders disclosure entries as Tool Disclosure lines. A `manual` entry, or
  every entry with `full: true`, shows its manual and schema; the rest show
  one line.
  """
  def render_entries(entries, runtime_kind \\ :internal, opts \\ []) when is_list(entries) do
    full? = Keyword.get(opts, :full, false)
    strip_router_only_note? = Keyword.get(opts, :strip_router_only_note, false)

    Enum.map_join(entries, "\n", fn entry ->
      tag = if entry["router_only"] == true, do: " [router-only]", else: ""

      lines =
        if full? or entry["prompt_visibility"] == @manual do
          [
            "- #{entry["name"]}#{tag}: #{entry["summary"]}",
            restriction_line(entry),
            manual_line(entry, strip_router_only_note?),
            "  schema: " <> Jason.encode!(entry_schema(entry) || %{}),
            examples_line(entry, runtime_kind)
          ]
        else
          [
            "- #{entry["name"]}#{tag}: #{first_sentence(entry["summary"])}",
            restriction_line(entry)
          ]
        end

      lines |> Enum.reject(&is_nil/1) |> Enum.join("\n")
    end)
  end

  # A one-line tool shows only what it is for; its manual says the rest.
  @one_line_limit 100

  defp first_sentence(summary) do
    summary = summary |> to_string() |> String.trim()

    sentence =
      case Regex.run(~r/\A.+?[.!?](?=\s|\z)/su, summary) do
        [sentence] -> sentence
        _ -> summary
      end

    if String.length(sentence) <= @one_line_limit do
      sentence
    else
      cut = String.slice(sentence, 0, @one_line_limit)
      String.replace(cut, ~r/\s+\S*\z/u, "") <> "…"
    end
  end

  # The flag line only earns its place when it carries a restriction; the
  # all-true case is stated once in the section preamble.
  defp restriction_line(entry) do
    restricted =
      Enum.reject(
        [
          {"manual_available", entry["manual_available"]},
          {"helpable", entry["helpable"]},
          {"callable", entry["callable"]}
        ],
        fn {_key, value} -> value != false end
      )

    case restricted do
      [] -> nil
      flags -> "  " <> Enum.map_join(flags, ", ", fn {key, _} -> "#{key}=false" end)
    end
  end

  # Registry manuals are the summary itself and dynamic manuals begin with
  # it, so only the part the summary does not already say is printed.
  defp manual_line(entry, strip_router_only_note?) do
    summary = to_string(entry["summary"] || "")
    manual = to_string(entry["manual"] || "")

    manual =
      if strip_router_only_note? and entry["router_only"] == true do
        note = router_only_note()

        manual
        |> String.replace_suffix("\n" <> note, "")
        |> String.replace_suffix(note, "")
      else
        manual
      end

    remainder =
      manual
      |> String.replace_prefix(summary, "")
      |> String.trim()

    if remainder == "", do: nil, else: "  manual: " <> remainder
  end

  # Placeholder examples generated from the schema (`"example path"`) say
  # nothing the schema does not; only authored examples are printed.
  defp examples_line(entry, runtime_kind) do
    examples = entry_examples(entry)

    schema = entry_schema(entry) || %{}

    if examples == %{} or examples == Tools.help_examples(entry["name"], schema) do
      nil
    else
      "  examples: " <> Jason.encode!(runtime_examples(examples, runtime_kind))
    end
  end

  @doc false
  def materialize(role, runtime_kind, ctx \\ %{}) do
    materialize_candidates(role, runtime_kind, ctx, dynamic_candidates(role, runtime_kind, ctx))
  end

  @doc false
  def materialize_prepared(role, runtime_kind, ctx, im_entries, mcp_entries)
      when is_map(ctx) and is_list(im_entries) and is_list(mcp_entries) do
    dynamic = dynamic_candidates_from(im_entries, mcp_entries)
    materialize_candidates(role, runtime_kind, ctx, dynamic)
  end

  @doc "Build a static disclosure without consulting dynamic provider seams."
  @spec materialize_static(String.t() | nil, atom(), map()) :: map()
  def materialize_static(role, runtime_kind, ctx \\ %{}) do
    materialize_candidates(role, runtime_kind, ctx, [])
  end

  defp quick_cua_candidates(candidates, false), do: candidates

  defp quick_cua_candidates(candidates, true) do
    Enum.filter(candidates, fn %{"name" => name} ->
      name in @internal_controls or Map.has_key?(@quick_cua_tools, name)
    end)
  end

  defp materialize_candidates("meeting", runtime_kind, _ctx, _dynamic) do
    %{
      "revision" => revision("meeting", runtime_kind, []),
      "tools" => [],
      "listed_fingerprints" => ""
    }
  end

  defp materialize_candidates(role, runtime_kind, ctx, dynamic) do
    disabled_tools = disabled_tools(ctx)
    workspace_grants = WorkspacePolicy.tool_grants(ctx)

    triage_investigation? =
      normalize_role(role) == "worker" and triage_investigation_context?(ctx)

    preset_reflection? =
      normalize_role(role) == "worker" and preset_reflection_context?(ctx)

    quick_cua? = runtime_kind == :internal and SalixAgent.RoundConfig.quick_cua_worker?(role, ctx)

    home_widget_intent? =
      not quick_cua? and not triage_investigation? and not preset_reflection? and
        SalixAgent.HomeSpaces.enabled?(ctx) and
        home_widget_intent?(ctx)

    candidate_list =
      all_candidates()
      |> Enum.reject(&is_nil/1)
      |> Enum.filter(&role_candidate?(&1, role))
      |> Enum.filter(&runtime_candidate?(&1, runtime_kind))
      |> Kernel.++(dynamic)
      |> quick_cua_candidates(quick_cua?)
      |> Enum.reject(fn candidate ->
        candidate["name"]
        |> SalixAgent.ToolPolicy.tool_permission_names()
        |> Enum.any?(&MapSet.member?(disabled_tools, &1))
      end)
      |> reject_disabled_memory_consultation(ctx)
      |> reject_disabled_condensed_workspace(ctx)
      |> Enum.filter(&SalixAgent.PluginPolicy.allowed_tool?(ctx, &1["name"]))
      |> Enum.filter(&SalixAgent.RecommendationPolicy.allowed_disclosure?(ctx, &1))
      |> Enum.filter(&SalixAgent.GuestPolicy.allowed_disclosure?(ctx, &1))
      |> Enum.filter(&SalixAgent.HomeSpaces.allowed_disclosure?(ctx, &1))
      |> Enum.filter(&SalixAgent.CollaborationPolicy.allowed_disclosure?(ctx, &1))
      |> Enum.filter(&SalixAgent.PrivacyCftPolicy.allowed_disclosure?(ctx, &1))
      |> Enum.filter(&SalixAgent.CrossSwarmAskPolicy.allowed_disclosure?(ctx, &1))
      |> Enum.filter(&SalixAgent.CxoDreamingPolicy.allowed_disclosure?(ctx, &1))
      |> Enum.filter(&SalixAgent.GroupTriagePolicy.allowed_disclosure?(ctx, &1))
      |> Enum.filter(&SalixAgent.InspectorPolicy.allowed_disclosure?(ctx, &1))
      |> Enum.map(&SalixAgent.InspectorPolicy.describe(&1, ctx))
      |> reject_unconfigured_capabilities(role, ctx)
      |> Enum.filter(
        &WorkspacePolicy.allowed_tool?(workspace_grants, &1["__workspace_capability__"])
      )
      |> Enum.map(&SalixAgent.Tools.GroupSearch.describe(&1, ctx))
      |> Enum.map(&SalixAgent.Tools.DynamicUI.describe(&1, normalize_role(role), ctx))
      |> reject_for_sandboxes(role, ctx)
      |> Enum.with_index()
      |> Enum.map(fn {candidate, index} -> Map.put(candidate, "__order__", index) end)

    visibility =
      cond do
        quick_cua? -> :quick_cua
        triage_investigation? -> true
        preset_reflection? -> :preset_reflection
        home_widget_intent? -> :home_widget_intent
        true -> false
      end

    tools =
      candidate_list
      |> Enum.map(&candidate_to_disclosure(&1, role, runtime_kind, visibility))
      |> Enum.uniq_by(& &1["name"])
      |> Enum.sort_by(& &1["__order__"])
      |> Enum.map(&Map.drop(&1, ["__order__"]))

    # The revision covers the full entries. The stored entries then omit
    # what the registry already holds; see `entry_schema/1`.
    stored = compact_registry_entries(tools)

    disclosure = %{
      "revision" => revision(role, runtime_kind, tools),
      "tools" => stored,
      "listed_fingerprints" => fingerprints_of(stored),
      "intelligent_ui_enabled" => SalixStore.IntelligentUI.enabled?(ctx)
    }

    cond do
      quick_cua? -> Map.put(disclosure, "quick_cua", true)
      triage_investigation? -> Map.put(disclosure, "triage_investigation", true)
      preset_reflection? -> Map.put(disclosure, "preset_reflection", true)
      true -> disclosure
    end
  end

  @doc """
  The tools the prompt's Tool Disclosure lists: callable and not hidden.
  """
  def listed_tools(%{"tools" => tools}) when is_list(tools) do
    Enum.filter(tools, fn tool ->
      tool["callable"] == true and tool["prompt_visibility"] != @hidden and
        is_binary(tool["name"]) and tool["name"] != ""
    end)
  end

  def listed_tools(_disclosure), do: []

  @doc """
  One `name=digest` line per listed tool, sorted by name, so a later
  revision can name the tools that were added, changed or removed. The
  digest covers what the model sees of the tool, its registry schema
  included. One string keeps the stored provider state a single leaf.
  """
  def listed_fingerprints(%{"listed_fingerprints" => fingerprints}) when is_binary(fingerprints),
    do: fingerprints

  def listed_fingerprints(disclosure), do: fingerprints_of(disclosure_tools(disclosure))

  defp disclosure_tools(%{"tools" => tools}) when is_list(tools), do: tools
  defp disclosure_tools(_disclosure), do: []

  defp fingerprints_of(tools) do
    %{"tools" => tools}
    |> listed_tools()
    |> Enum.map(fn tool ->
      digest =
        tool
        |> Map.take(~w(prompt_visibility summary manual manual_available helpable router_only))
        |> Map.put("input_schema", entry_schema(tool))
        |> Jason.encode!()
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.url_encode64(padding: false)
        |> binary_part(0, 8)

      tool["name"] <> "=" <> digest
    end)
    |> Enum.sort()
    |> Enum.join("\n")
  end

  @doc """
  The input schema of a disclosure entry. A registry tool's entry omits an
  unchanged schema, and this reads it from the registry.
  """
  def entry_schema(%{"input_schema" => schema}) when is_map(schema), do: schema

  def entry_schema(%{"name" => name}) do
    case Tools.find_entry(to_string(name)) do
      nil -> nil
      entry -> Tools.entry_schema(entry)
    end
  end

  def entry_schema(_entry), do: nil

  @doc """
  The help examples of a disclosure entry. A registry tool's entry omits its
  generated examples, and this generates them again from the schema.
  """
  def entry_examples(%{"examples" => examples}) when is_map(examples), do: examples

  def entry_examples(%{"name" => name} = entry) do
    case entry_schema(entry) do
      schema when is_map(schema) -> Tools.help_examples(to_string(name), schema)
      _ -> %{}
    end
  end

  def entry_examples(_entry), do: %{}

  # Registry schemas and generated examples are most of a session's
  # disclosure, and every session config, round snapshot and tool context
  # copies it. An entry keeps them only when they differ from the registry.
  defp compact_registry_entries(tools) do
    registry_schemas = Map.new(Tools.registry(), &{Tools.entry_name(&1), Tools.entry_schema(&1)})

    Enum.map(tools, fn entry ->
      {registry?, entry} = Map.pop(entry, "__registry__")

      if registry? and Map.fetch(registry_schemas, entry["name"]) == {:ok, entry["input_schema"]},
        do: Map.drop(entry, ["input_schema", "examples"]),
        else: entry
    end)
  end

  @doc false
  def callable?(ctx, tool_name) do
    SalixAgent.PlatformCapabilities.allowed?(ctx, tool_name) and runtime_allowed?(ctx, tool_name) and
      match?(%{"callable" => true}, find_disclosure_entry(ctx, tool_name))
  end

  @doc false
  def helpable?(ctx, tool_name) do
    SalixAgent.PlatformCapabilities.allowed?(ctx, tool_name) and runtime_allowed?(ctx, tool_name) and
      match?(%{"helpable" => true}, find_disclosure_entry(ctx, tool_name))
  end

  @doc false
  def find_disclosure_entry(ctx, tool_name) do
    case cached_disclosure(ctx) do
      %{"tools" => tools} ->
        Enum.find(tools, &(&1["name"] == to_string(tool_name || "")))

      _ ->
        nil
    end
  end

  defp cached_disclosure(ctx) when is_map(ctx) do
    case Map.get(ctx, :tool_disclosure) do
      %{"tools" => tools} = disclosure when is_list(tools) -> disclosure
      _ -> nil
    end
  end

  defp cached_disclosure(_ctx), do: nil

  # Re-check the registry-owned runtime boundary at execution/help time rather
  # than trusting only the cached session disclosure. This keeps a session
  # created before a runtime restriction was deployed from calling a tool that
  # its stale disclosure still contains.
  defp runtime_allowed?(ctx, tool_name) do
    case Tools.find_entry(to_string(tool_name || "")) do
      nil ->
        true

      entry ->
        case Tools.entry_runtimes(entry) do
          [] -> true
          runtimes -> runtime_kind(ctx) in runtimes
        end
    end
  end

  defp runtime_kind(ctx) when is_map(ctx) do
    case Map.get(ctx, :runtime_kind, Map.get(ctx, "runtime_kind", :internal)) do
      kind when kind in [:internal, :script] -> kind
      "script" -> :script
      _internal_or_unknown -> :internal
    end
  end

  defp runtime_kind(_ctx), do: :internal

  defp runtime_call_instruction(:external) do
    "Call each listed tool by its canonical name through the CFT MCP server (dots become `__` in MCP tool names, for example `im_api__internal__send_message`); tools not in your MCP tool list are reached with `cft_tool_search`, `cft_tool_help` and `cft_tool_call`."
  end

  defp runtime_call_instruction(_runtime_kind) do
    "Call the session controls `wait_for` and `end_turn` directly. Call other business tools through the single outer LLM tool named `call`. In that outer call's arguments, set `tool` to the target canonical tool, for example `fs.read_file` or `help`, and set `params` to that target tool's JSON object parameters. If the target tool and valid parameters are already known, call it directly. To inspect a tool, call target tool `help` with params like {\"tool\":\"fs.read_file\"}."
  end

  defp runtime_help_instruction(:external) do
    "Every listed tool is callable unless a line under it says otherwise. Tools already in your MCP tool list already carry their full input schema—call them directly without calling `cft_tool_help` first; only use `cft_tool_search`, `cft_tool_help`, and `cft_tool_call` for tools not in your MCP tool list."
  end

  defp runtime_help_instruction(_runtime_kind) do
    "Every listed tool is callable and has a help manual unless a line under it says otherwise. A tool listed with one line and no schema: read it with help before its first call in this session."
  end

  defp runtime_examples(examples, runtime_kind) when is_map(examples) do
    key =
      cond do
        runtime_kind == :script ->
          "script"

        true ->
          "internal_llm"
      end

    case Map.get(examples, key) do
      nil -> examples
      example -> %{key => example}
    end
  end

  defp all_candidates do
    registry_candidates =
      Tools.registry()
      |> Kernel.++([SalixAgent.Tools.AsyncOps.wait_for_def()])
      |> Enum.map(&registry_candidate(&1, :registry))

    registry_candidates
  end

  defp dynamic_candidates(role, runtime_kind, ctx) do
    im_ctx = ctx |> Map.put(:role, role) |> Map.put(:runtime_kind, runtime_kind)

    dynamic_candidates_from(
      SalixAgent.Tools.ImRouter.dynamic_disclosure_entries(im_ctx),
      SalixAgent.Tools.MCP.dynamic_disclosure_entries(ctx)
    )
  end

  defp dynamic_candidates_from(im_source, mcp_source) do
    im_entries =
      im_source
      |> Enum.map(fn entry ->
        entry
        |> Map.put_new("manual_available", true)
        |> Map.put_new("discovery_sources", ["im.provider_apis_list"])
        |> Map.put("__source__", :dynamic)
      end)

    mcp_entries =
      mcp_source
      |> Enum.map(fn entry ->
        entry
        |> Map.put_new("manual_available", true)
        |> Map.put_new("discovery_sources", ["mcp.list", "mcp_manager.reconnect"])
        |> Map.put("__source__", :dynamic)
      end)

    im_entries ++ mcp_entries
  end

  defp registry_candidate(entry, source) do
    name = Tools.entry_name(entry)
    schema = Tools.entry_schema(entry)

    if name in @internal_llm_envelope do
      nil
    else
      %{
        "name" => name,
        "summary" => Tools.entry_summary(entry),
        "manual_available" => true,
        "input_schema" => schema,
        "manual" =>
          case name do
            "meeting.preparation.publish_report" ->
              SalixAgent.Tools.MeetingPreparation.manual(name)

            "meeting.preparation.publish_personal_report" ->
              SalixAgent.Tools.MeetingPreparation.manual(name)

            _ ->
              Tools.entry_description(entry)
          end,
        "examples" => Tools.help_examples(name, schema),
        "discovery_sources" => [],
        "roles" => Tools.entry_roles(entry),
        "runtimes" => Tools.entry_runtimes(entry),
        "__workspace_capability__" => Tools.entry_workspace_capability(entry),
        "__source__" => source
      }
      |> maybe_put_safety(Tools.entry_safety(entry))
    end
  end

  defp candidate_to_disclosure(candidate, role, runtime_kind, visibility) do
    normalized_role = normalize_role(role)
    name = candidate["name"]

    %{
      "name" => name,
      "prompt_visibility" =>
        if(name in @internal_controls,
          do: @hidden,
          else: default_visibility(candidate, normalized_role, visibility)
        ),
      "summary" => candidate["summary"] || "",
      "manual_available" => candidate["manual_available"] != false,
      "helpable" => candidate["helpable"] != false,
      "callable" => candidate["callable"] != false and callable_surface?(name, runtime_kind),
      "input_schema" => candidate["input_schema"] || %{},
      "manual" => candidate["manual"] || candidate["summary"] || "",
      "examples" => candidate["examples"] || %{},
      "discovery_sources" => candidate["discovery_sources"] || [],
      "__order__" => candidate["__order__"],
      # Registry candidates carry the registry schema and generated examples.
      "__registry__" => candidate["__source__"] == :registry
    }
    |> maybe_put_safety(candidate["safety"])
    |> maybe_put_external_safe(candidate)
    |> maybe_mark_router_only(candidate, role)
  end

  # A Router delegates to Workers, so it must know which of its tools a Worker
  # lacks. The mark comes from the same role metadata that removes the tool
  # from a Worker's disclosure.
  @router_only_note "Router only: a Worker cannot call this tool. Use it yourself and put its result in the Task content instead of telling a Worker to use it."

  @doc false
  def router_only_note, do: @router_only_note

  defp maybe_mark_router_only(disclosure, candidate, role) do
    roles = List.wrap(candidate["roles"])

    router_only? =
      normalize_role(role) == "router" and
        ((roles != [] and "worker" not in roles) or
           SalixAgent.Tools.WorkspaceKnowledge.write_tool?(candidate["name"]))

    if router_only? do
      disclosure
      |> Map.put("router_only", true)
      |> Map.update!("manual", &String.trim("#{&1}\n#{@router_only_note}"))
    else
      disclosure
    end
  end

  defp maybe_put_safety(disclosure, safety) when is_binary(safety) and safety != "",
    do: Map.put(disclosure, "safety", safety)

  defp maybe_put_safety(disclosure, _safety), do: disclosure

  # Read back when the tool is called (`SalixAgent.ExternalChatPolicy`).
  defp maybe_put_external_safe(disclosure, %{"external_safe" => true}),
    do: Map.put(disclosure, "external_safe", true)

  defp maybe_put_external_safe(disclosure, _candidate), do: disclosure

  defp callable_surface?(name, :internal) when name in @internal_controls, do: true
  defp callable_surface?(name, _runtime_kind) when name in @internal_controls, do: false
  defp callable_surface?(_name, _runtime_kind), do: true

  defp runtime_candidate?(%{"runtimes" => runtimes}, runtime_kind)
       when is_list(runtimes) and runtimes != [],
       do: runtime_kind in runtimes

  defp runtime_candidate?(%{"name" => name}, runtime_kind) when name in @internal_controls,
    do: runtime_kind == :internal

  defp runtime_candidate?(_candidate, _runtime_kind), do: true

  defp role_candidate?(%{"roles" => roles}, role) when is_list(roles) and roles != [] do
    normalize_role(role) in roles
  end

  defp role_candidate?(_candidate, _role), do: true

  # Production runtime configuration always supplies this Group-owned flag.
  # Its absence keeps static/offline registry inspection role-based; an
  # explicit false removes the tool from prompt, help, and call surfaces.
  defp reject_disabled_memory_consultation(candidates, ctx) do
    enabled =
      Map.get(
        ctx,
        :memory_ask_worker_enabled,
        Map.get(ctx, "memory_ask_worker_enabled", :not_materialized)
      )

    if enabled == false do
      Enum.reject(candidates, &(&1["name"] == "memory.ask_worker"))
    else
      candidates
    end
  end

  # The Condensed Workspace tool exists only while its Group flag is on. Unlike
  # memory consultation, an absent flag also hides it: the feature is opt-in.
  defp reject_disabled_condensed_workspace(candidates, ctx) do
    if Map.get(ctx, :condensed_workspace_enabled, Map.get(ctx, "condensed_workspace_enabled")) ==
         true do
      candidates
    else
      Enum.reject(candidates, &(&1["name"] == SalixAgent.CondensedWorkspace.tool_name()))
    end
  end

  # ---- tenant-configuration capability gating ----

  # `oauth.*` and `composio.*` are integration surfaces a tenant explicitly
  # opts into (OAuth client credentials / a Composio API key, each with a
  # platform-default fallback). A tenant on only one path should not carry the
  # other path's dead tools in every session prompt, so a capability family
  # whose tenant configuration definitively resolves to :not_configured is
  # dropped from the disclosure entirely (not just hidden — it also stops
  # being callable/helpable).
  #
  # Fail-open on anything less than a definitive answer: no wired store seam
  # (bare runtimes/tests), a blank tenant in ctx, or a transient store error
  # keeps the family visible — suppression must never depend on store uptime,
  # and the tools themselves error politely when actually unconfigured.
  defp reject_unconfigured_capabilities(candidates, role, ctx) do
    tenant = tenant_id(ctx)
    role_ctx = Map.put(ctx, :role, normalize_role(role))

    candidates =
      if tenant == "" do
        candidates
      else
        candidates
        |> maybe_reject_family("composio.", fn -> composio_configured?(tenant) end)
      end

    candidates
    |> maybe_reject_family("group.", fn -> group_search_configured?(ctx) end)
    |> maybe_reject_family("knowledge.", fn ->
      SalixAgent.Tools.WorkspaceKnowledge.available?(role_ctx)
    end)
    |> reject_disallowed_workspace_knowledge_writes(role, role_ctx)
    |> maybe_reject_family("swarm.", fn -> Map.get(ctx, :cross_swarm_ask) == true end)
    |> maybe_reject_family("cxo.", fn ->
      SalixAgent.Tools.CxoTaskSearch.enabled?(tenant_id(ctx), group_id(ctx))
    end)
    |> maybe_reject_family("dreaming.", fn ->
      SalixAgent.Tools.CxoDreaming.enabled?(tenant_id(ctx), group_id(ctx))
    end)
    |> maybe_reject_family("station.", fn -> SalixAgent.Stations.offered?(ctx) end)
    |> maybe_reject_family("personal_im.", fn ->
      SalixAgent.Tools.PersonalIMSend.disclosed?(ctx)
    end)
    |> maybe_reject_family("proactive.", fn ->
      SalixAgent.Tools.Proactive.disclosed?(role_ctx)
    end)
    |> reject_unconfigured_media(ctx)
    |> reject_unconfigured_colab(ctx)
    |> reject_unconfigured_asc(ctx)
  end

  defp reject_disallowed_workspace_knowledge_writes(candidates, role, role_ctx) do
    if normalize_role(role) == "worker" and
         not SalixAgent.Tools.WorkspaceKnowledge.write_available?(role_ctx) do
      write_tools = SalixAgent.Tools.WorkspaceKnowledge.write_tools()
      Enum.reject(candidates, &(&1["name"] in write_tools))
    else
      candidates
    end
  end

  defp reject_unconfigured_colab(candidates, ctx) do
    has_colab? = Enum.any?(candidates, &String.starts_with?(&1["name"], "colab."))

    if not has_colab? do
      candidates
    else
      tenant = tenant_id(ctx)
      group = group_id(ctx)

      cond do
        tenant == "" or group == "" ->
          candidates

        SalixStore.TenantProfiles.router_only?(tenant) ->
          Enum.reject(candidates, &String.starts_with?(&1["name"], "colab."))

        SalixAgent.Colab.Account.has_active_account?(tenant, group) ->
          candidates

        true ->
          case owner_has_colab_leases?(tenant, ctx) do
            :yes ->
              Enum.reject(
                candidates,
                &(&1["name"] in ~w(colab.exec colab.upload colab.download))
              )

            :no ->
              Enum.reject(candidates, &String.starts_with?(&1["name"], "colab."))

            :error ->
              candidates
          end
      end
    end
  rescue
    _ -> candidates
  end

  defp reject_unconfigured_asc(candidates, ctx) do
    has_asc? = Enum.any?(candidates, &String.starts_with?(&1["name"], "asc."))

    if not has_asc? do
      candidates
    else
      tenant = tenant_id(ctx)
      group = group_id(ctx)
      always_available = SalixAgent.Tools.AppStoreConnect.always_available_tools()
      plugin_only = SalixAgent.Tools.AppStoreConnect.plugin_only_tools()

      cond do
        tenant == "" or group == "" ->
          candidates

        SalixStore.TenantProfiles.router_only?(tenant) ->
          Enum.reject(candidates, &String.starts_with?(&1["name"], "asc."))

        SalixAgent.PluginStore.enabled?(tenant, group, "app-store-connect") ->
          if SalixAgent.AppStoreConnect.Account.has_active_account?(tenant, group) do
            candidates
          else
            allowed = always_available ++ plugin_only

            Enum.reject(candidates, fn candidate ->
              name = candidate["name"]
              String.starts_with?(name, "asc.") and name not in allowed
            end)
          end

        true ->
          Enum.reject(candidates, fn candidate ->
            name = candidate["name"]
            String.starts_with?(name, "asc.") and name not in always_available
          end)
      end
    end
  rescue
    _ -> candidates
  end

  defp owner_has_colab_leases?(tenant, ctx) do
    group = group_id(ctx)

    with true <- group != "",
         {:ok, scope} <- SalixAgent.Colab.Leases.owner_scope(ctx) do
      case SalixAgent.Colab.Leases.has_owner_leases?(tenant, group, scope) do
        {:ok, true} -> :yes
        {:ok, false} -> :no
        {:error, _} -> :error
      end
    else
      _ -> :no
    end
  end

  defp reject_unconfigured_media(candidates, ctx) do
    has_image? = Enum.any?(candidates, &(&1["name"] == "image.generate"))
    has_video? = Enum.any?(candidates, &(&1["name"] == "video.generate"))
    agent = Map.get(ctx, :agent_id, Map.get(ctx, "agent_id"))

    if (not has_image? and not has_video?) or
         is_nil(SystemsRuntime.get_env(:salix_agent, :media_resolver)) or
         not is_binary(agent) or agent == "" do
      candidates
    else
      case SalixAgent.MediaResolver.resolve(agent) do
        {:ok, media} when is_map(media) ->
          keep_image? = SalixAgent.MediaResolver.generation_configured?(media["image_config"])
          keep_video? = SalixAgent.MediaResolver.generation_configured?(media["video_config"])

          Enum.reject(candidates, fn candidate ->
            (candidate["name"] == "image.generate" and not keep_image?) or
              (candidate["name"] == "video.generate" and not keep_video?)
          end)

        {:ok, nil} ->
          Enum.reject(candidates, &(&1["name"] in ~w(image.generate video.generate)))

        _ ->
          candidates
      end
    end
  end

  # Where the Group's Cloud VM is retired (`SalixAgent.Sandboxes.cloud_vm_retired?/1`)
  # its tools are not offered. A Router creates Tasks, and a Worker creates
  # child Tasks from within its own Task in any Group (`SalixIM.Provider.Internal`).
  # A round's context carries the answer from its one read of the Group
  # record (`SalixAgent.RoundConfig`).
  defp reject_for_sandboxes(candidates, role, ctx) do
    cond do
      cloud_vm_retired?(ctx) ->
        Enum.reject(candidates, &String.starts_with?(&1["name"], "cloud_vm."))

      normalize_role(role) in ["router", "worker"] or
          SalixAgent.CollaborationPolicy.restricted?(ctx) ->
        candidates

      true ->
        Enum.reject(candidates, &(&1["name"] == "im_api.internal.task.create"))
    end
  end

  defp cloud_vm_retired?(ctx) do
    case Map.get(ctx, :cloud_vm_retired) do
      retired when is_boolean(retired) ->
        retired

      nil ->
        group = group_id(ctx)
        SalixAgent.Sandboxes.cloud_vm_retired?(if group != "", do: group)
    end
  end

  defp maybe_reject_family(candidates, prefix, configured_fn) do
    has_family? = Enum.any?(candidates, &String.starts_with?(&1["name"], prefix))

    if has_family? and not configured_fn.() do
      Enum.reject(candidates, &String.starts_with?(&1["name"], prefix))
    else
      candidates
    end
  end

  # Any supported provider with resolvable client credentials (tenant record
  # or platform default — the store's provider_app already falls back) keeps
  # the oauth.* family visible.
  defp group_search_configured?(ctx) do
    SalixAgent.Tools.GroupSearch.authorized_targets(tenant_id(ctx), group_id(ctx)) != []
  end

  defp composio_configured?(tenant) do
    case SalixAgent.ComposioStore.impl() do
      nil ->
        true

      _mod ->
        case SalixAgent.ComposioStore.settings(tenant) do
          {:ok, _settings} -> true
          {:error, :not_configured} -> false
          _other -> true
        end
    end
  end

  defp tenant_id(ctx) when is_map(ctx) do
    ctx
    |> Map.get(:tenant_id, Map.get(ctx, "tenant_id", ""))
    |> to_string()
    |> String.trim()
  end

  defp tenant_id(_ctx), do: ""

  defp group_id(ctx) when is_map(ctx) do
    ctx
    |> Map.get(:group_id, Map.get(ctx, "group_id", ""))
    |> to_string()
    |> String.trim()
  end

  defp group_id(_ctx), do: ""

  defp disabled_tools(ctx) when is_map(ctx) do
    ctx
    |> Map.get(:disabled_tools, Map.get(ctx, "disabled_tools", []))
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> MapSet.new()
  end

  defp disabled_tools(_ctx), do: MapSet.new()

  defp normalize_role(nil), do: "worker"
  defp normalize_role(role), do: to_string(role)

  defp triage_investigation_context?(ctx) when is_map(ctx) do
    triage_investigation_origin?(SalixStore.ActingPerson.origin(ctx)) or
      Enum.any?(
        List.wrap(ctx[:trusted_origins] || ctx["trusted_origins"]),
        &triage_investigation_origin?/1
      ) or
      List.wrap(ctx[:triage_scopes] || ctx["triage_scopes"]) != [] or
      ctx[:triage_investigation] == true or
      ctx["triage_investigation"] == true
  end

  defp triage_investigation_context?(_ctx), do: false

  defp triage_investigation_origin?(origin) when is_map(origin),
    do: is_map(origin["triage_investigation"])

  defp triage_investigation_origin?(_origin), do: false

  defp preset_reflection_context?(ctx) when is_map(ctx) do
    preset_reflection_origin?(SalixStore.ActingPerson.origin(ctx)) or
      Enum.any?(
        List.wrap(ctx[:trusted_origins] || ctx["trusted_origins"]),
        &preset_reflection_origin?/1
      )
  end

  defp preset_reflection_context?(_ctx), do: false

  defp preset_reflection_origin?(origin) when is_map(origin),
    do: origin["preset_reflection"] == true

  defp preset_reflection_origin?(_origin), do: false

  @preset_reflection_summary_tools ~w(
    im_api.internal.read_conversation
    im_api.internal.search_conversations
  )

  @home_widget_manual_tools ~w(ui.create home.widget.pin home.widget.update)
  @home_widget_intent_re ~r/(?:^|\s)\/?new[\s-]+widget\b|\bhome\s+widget\b|\b(?:refresh|update|edit|reply\s+to|remake|redesign|rebuild|recreate|rewrite|redo|restyle|modify|revamp)\s+(?:this\s+|the\s+|my\s+)?(?:home\s+)?widget\b|target_widget_id\s*:\s*hwg_[A-Za-z0-9_-]{16,36}|(?:新建|创建|编辑|刷新|更新|回复|重做|重构|重写|修改|改造|优化|换个样式|重新做|重新生成)\s*(?:这个|该|一下|个)?\s*(?:卡片|组件|widget)/iu

  @doc """
  Returns true when the current turn context indicates Home Widget creation or
  editing intent (such as `/New widget`, `New widget for ...`, Refresh/Reply,
  remake/redesign requests, a `target_widget_id: hwg_...` / `widget_action: reply` /
  `source: "home_widget"` marker via `SalixAgent.Tools.HomeWidgets.home_widget_context?/1`,
  or an explicit `home_widget_intent` marker), allowing `ToolDisclosure` to
  promote `ui.create`, `home.widget.pin`, and `home.widget.update`
  directly to `@manual` visibility so the first round needs zero `tool.help` calls.
  """
  def home_widget_intent?(ctx) when is_map(ctx) do
    ctx[:home_widget_intent] == true or
      ctx["home_widget_intent"] == true or
      SalixAgent.Tools.HomeWidgets.home_widget_context?(ctx) or
      present_widget_intent_text?(
        ctx[:user_message] || ctx["user_message"] || ctx[:input_text] || ctx["input_text"] ||
          ctx[:turn_text] || ctx["turn_text"]
      ) or
      home_widget_intent_origin?(SalixStore.ActingPerson.origin(ctx)) or
      home_widget_intent_origin?(ctx[:origin] || ctx["origin"]) or
      Enum.any?(
        List.wrap(ctx[:trusted_origins] || ctx["trusted_origins"]),
        &home_widget_intent_origin?/1
      )
  end

  def home_widget_intent?(_ctx), do: false

  defp home_widget_intent_origin?(origin) when is_map(origin) do
    origin["home_widget_intent"] == true or
      present_widget_intent_text?(origin["command"] || origin["text"] || origin["message_text"])
  end

  defp home_widget_intent_origin?(_origin), do: false

  defp present_widget_intent_text?(text) when is_binary(text),
    do: Regex.match?(@home_widget_intent_re, text)

  defp present_widget_intent_text?(_), do: false

  defp default_visibility(_candidate, "worker", :quick_cua), do: @summary

  defp default_visibility(%{"name" => name}, "worker", :preset_reflection)
       when name in @preset_reflection_summary_tools,
       do: @summary

  defp default_visibility(%{"name" => name}, _role, :home_widget_intent)
       when name in @home_widget_manual_tools,
       do: @manual

  defp default_visibility(candidate, role, :home_widget_intent),
    do: default_visibility(candidate, role, false)

  defp default_visibility(%{"name" => name}, _role, true)
       when name in @triage_manual_tools or name in @triage_common_manual_tools,
       do: @manual

  defp default_visibility(%{"name" => name}, _role, true)
       when name in @triage_summary_tools or name in @triage_worker_summary_tools,
       do: @summary

  defp default_visibility(_candidate, _role, true), do: @hidden

  defp default_visibility(%{"name" => "ui.create"}, "router", false), do: @summary

  defp default_visibility(%{"name" => "home." <> _}, "router", false), do: @summary

  defp default_visibility(%{"name" => name}, "router", false)
       when name in @router_summary_im_tools,
       do: @summary

  defp default_visibility(%{"name" => name}, role, false)
       when role in ["router", "worker"] and name in @standard_im_read_summary_tools,
       do: @summary

  defp default_visibility(candidate, _role, _triage_investigation?),
    do: default_visibility(candidate)

  defp default_visibility(%{"name" => name}) when name in @common_tools, do: @manual

  # Other IM provider operations are not pre-disclosed. The model lists them
  # with `im.provider_apis_list` and reads one with `help` before its first call.
  defp default_visibility(%{"name" => "im_api." <> _operation}), do: @hidden

  # Opt-in: an Agent that has the tool is expected to use it without a help round.
  defp default_visibility(%{"name" => "condensed_workspace.update"}), do: @manual

  # Group-gated: `group.search_conversations` carries the authorized target
  # Groups (`GroupSearch.describe/2`), which a one-line entry would cut off.
  defp default_visibility(%{"name" => "group." <> _operation}), do: @manual

  # Group-gated: only a `"cxo"` Group with its CXO global read on has them.
  defp default_visibility(%{"name" => "cxo." <> _operation}), do: @manual

  # Group-gated: only a `"cxo"` Group has them.
  defp default_visibility(%{"name" => "dreaming." <> _operation}), do: @manual

  # Other dynamic entries, such as MCP tools, have their own discovery tools.
  defp default_visibility(%{"__source__" => :dynamic}), do: @hidden

  # Listed as a one-line summary so the Router discovers it without a
  # `help("plugin")` round, then reads its schema with `help` before its first
  # call. Plugin definitions stay hidden.
  defp default_visibility(%{"name" => "plugin.request_install"}), do: @summary
  defp default_visibility(%{"name" => "task.request_create"}), do: @summary

  defp default_visibility(%{"name" => "personal_im." <> _operation}), do: @manual

  defp default_visibility(%{"name" => "knowledge." <> _operation}), do: @manual

  defp default_visibility(%{"name" => name}) do
    if Enum.any?(discovery_namespaces(), &String.starts_with?(name, &1 <> ".")),
      do: @hidden,
      else: @summary
  end

  @doc false
  def discovery_namespaces,
    do:
      ~w(mcp_manager plugin calendar inbound_api ssh tailnet browser colab asc im_api.internal.label)

  defp wait_for_spec do
    entry = SalixAgent.Tools.AsyncOps.wait_for_def()

    %{
      "name" => "wait_for",
      "description" => Tools.entry_description(entry),
      "input_schema" => Tools.entry_schema(entry),
      "auto_wait_timeout_seconds" => Tools.entry_auto_wait_seconds(entry)
    }
  end

  defp revision(role, runtime_kind, tools) do
    entries =
      tools
      |> Enum.map(fn entry ->
        Map.take(entry, [
          "name",
          "prompt_visibility",
          "summary",
          "manual",
          "input_schema",
          "examples",
          "manual_available",
          "helpable",
          "callable",
          "discovery_sources"
        ])
      end)
      |> Enum.sort_by(& &1["name"])

    :crypto.hash(
      :sha256,
      Jason.encode!(%{
        contract: @revision_contract,
        role: role,
        runtime_kind: runtime_kind,
        tools: entries
      })
    )
    |> Base.encode16(case: :lower)
  end
end
