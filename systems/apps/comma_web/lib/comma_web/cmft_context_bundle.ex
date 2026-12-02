defmodule CommaWeb.CmftContextBundle do
  @moduledoc """
  The authoritative context a CMFT station runs a Swarm agent with: the same
  system prompt the cloud round would use, plus what a station runtime needs
  that the cloud round gets from its own loop.

  `build/4` returns `system_instructions`, `context_rev`, `runtime`, `model`
  and `effort` for one agent (the Swarm's Router or one of its Workers):

    * the session prompt of `SalixAgent.RoundConfig` for the agent's role
      (`router_system_prompt`/`system_prompt`, `reply_style`, purpose, Tool
      Disclosure after `disabled_tools`, role and inspector filtering, and the
      skill index of `SalixAgent.SkillProjection`);
    * the group facts (`SalixAgent.GroupContext`);
    * for a Router, the Swarm's Worker roster and the installed/installable
      plugin catalog (`SalixAgent.PluginCatalogContext`);
    * the CMFT delivery contract: replies go out only through `im_api.*`
      tools of the CFT MCP server, silence is allowed, how to reach the whole
      catalog (`cft_tool_search`, `cft_tool_help`, `cft_tool_call`) and files
      (`cft_vfs_read`, `cft_vfs_write`), and, on a bound Monoid workspace, how
      its own `chat_create`/`station_task` differ from CFT Workers.

  `context_rev` is a content digest: a station re-injects the instructions only
  when it changes. A failed prompt read degrades to the CMFT contract alone; it
  never blocks a dispatch.
  """

  alias SalixAgent.ToolPolicy

  @roster_limit 50
  @cloud_loop_controls ~w(wait_for end_turn call help)
  @default_runtime "claude"
  @runtimes ~w(claude codex)

  @type target_kind :: :station | :workspace

  @spec build(String.t(), String.t(), map(), target_kind(), map()) :: map()
  def build(agent_id, role, project_ctx, target_kind, inbound \\ %{})
      when is_binary(agent_id) and role in ["router", "worker"] and is_map(project_ctx) do
    record =
      case SalixAgent.AgentControl.get_record(agent_id) do
        {:ok, rec} -> rec
        _ -> %{}
      end

    prompt =
      session_prompt(
        agent_id,
        role,
        record,
        session_context(agent_id, inbound),
        project_ctx[:router_agent_id]
      )

    sections =
      [
        prompt,
        group_section(project_ctx),
        if(role == "router", do: roster_section(project_ctx)),
        if(role == "router", do: plugin_section(project_ctx, role)),
        cmft_contract(role, project_ctx, target_kind)
      ]
      |> Enum.reject(&(is_nil(&1) or &1 == ""))

    instructions = Enum.join(sections, "\n\n")
    {runtime, model, effort} = runtime_model(record, project_ctx, target_kind)

    %{
      "system_instructions" => instructions,
      "context_rev" => digest_rev(instructions),
      "runtime" => runtime,
      "model" => model,
      "effort" => effort
    }
  end

  # The Session as the cloud round would see it for this input: its own
  # context (identity, admitted sources, current trusted origins) plus this
  # input's source id and trusted origin, so Task-delegated grants and Triage
  # instructions apply to the prompt as they would in Salix.
  @doc false
  def session_context(agent_id, inbound) do
    session_id = inbound[:session_id]

    base =
      with true <- is_binary(session_id),
           {:ok, session} <- SalixAgent.InternalSessionStore.read(agent_id, session_id) do
        SalixAgent.RoundConfig.round_session_context(session)
      else
        _ -> %{}
      end
      |> then(&if(is_binary(session_id), do: Map.put(&1, :session_id, session_id), else: &1))

    origin = inbound[:trusted_origin]
    source = inbound[:source_message_id]

    base
    |> then(fn ctx ->
      if is_binary(source) and source != "",
        do: Map.update(ctx, :source_message_ids, [source], &Enum.uniq(List.wrap(&1) ++ [source])),
        else: ctx
    end)
    |> then(fn ctx ->
      if is_map(origin) and map_size(origin) > 0 do
        origin =
          if is_binary(source), do: Map.put_new(origin, "source_message_id", source), else: origin

        Map.update(ctx, :trusted_origins, [origin], &(List.wrap(&1) ++ [origin]))
      else
        ctx
      end
    end)
  rescue
    _ -> %{session_id: inbound[:session_id]}
  end

  # The session prompt of the agent's role for an external runtime
  # (`runtime_kind: :external`): the same sections as the cloud round, without
  # the cloud loop's own turn rules (`call`, `wait_for`, `end_turn`) that a
  # CMFT runtime does not have.
  defp session_prompt(agent_id, role, record, session_context, router_agent_id) do
    fun =
      SystemsRuntime.get_env(
        :comma_web,
        :cmft_session_config_fn,
        &SalixAgent.AgentActor.runtime_session_config/3
      )

    with {:ok, %{tool_disclosure: %{} = disclosure} = config} <-
           fun.(agent_id, %{session_context: session_context}, timeout: 10_000) do
      prompts =
        record
        |> SalixAgent.AgentRuntimeConfig.from_control()
        |> Map.get(:prompts, %{})
        |> worker_reply_style(role, router_agent_id)

      # The cloud loop's own controls are no tools of a CMFT runtime.
      disclosure =
        Map.update(disclosure, "tools", [], fn tools ->
          Enum.reject(List.wrap(tools), &(&1["name"] in @cloud_loop_controls))
        end)

      # The round configuration already materialized the skill projection.
      SalixAgent.ToolPolicy.compose_session_prompt(
        role,
        prompts,
        agent_id,
        :external,
        disclosure,
        skill_section(config, role)
      )
    else
      _ -> fallback_prompt(role)
    end
  rescue
    _ -> fallback_prompt(role)
  catch
    :exit, _ -> fallback_prompt(role)
  end

  # A Worker writes in the style the workspace owner chose on the Group's
  # Router (`SalixAgent.RoundConfig`), else the Worker default.
  defp worker_reply_style(prompts, "worker", router_agent_id) do
    style =
      with id when is_binary(id) <- router_agent_id,
           {:ok, %{"role" => "router"} = router} <- SalixAgent.AgentControl.get_record(id) do
        router["reply_style"]
      else
        _ -> nil
      end

    if is_binary(style) and style != "",
      do: Map.put(prompts, "reply_style", style),
      else: Map.delete(prompts, "reply_style")
  end

  defp worker_reply_style(prompts, _role, _router_agent_id), do: prompts

  defp skill_section(config, role) do
    case config[:miniskill_projection] do
      %{skills: skills} when is_list(skills) ->
        SalixAgent.SkillProjection.render_prompt_section(skills, role: role)

      _ ->
        nil
    end
  end

  defp fallback_prompt("router"),
    do: "You are this Agent Swarm's Router. Answer the team, and hand work to its Workers."

  defp fallback_prompt(_role),
    do: "You are a Worker of this Agent Swarm. Do the Task you were given and report back."

  defp group_section(ctx) do
    tenant = ctx[:tenant_id] || ctx[:salix_tenant_id]
    group = ctx[:group_id] || ctx[:salix_group_id]

    with true <- is_binary(tenant) and is_binary(group),
         {:ok, record} when is_map(record) <- SalixAgent.GroupContext.get(group, tenant) do
      facts =
        [
          {"name", record["name"]},
          {"description", record["description"]},
          {"purpose", record["purpose"]}
        ]
        |> Enum.flat_map(fn
          {k, v} when is_binary(v) and v != "" -> ["#{k}: #{String.slice(v, 0, 2_000)}"]
          _ -> []
        end)

      if facts == [], do: nil, else: "## Workspace\n\n" <> Enum.join(facts, "\n")
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp roster_section(ctx) do
    tenant = ctx[:tenant_id] || ctx[:salix_tenant_id]
    group = ctx[:group_id] || ctx[:salix_group_id]

    case SalixAgent.AgentControl.page_workers(tenant, group, limit: @roster_limit) do
      {:ok, %{items: [_ | _] = workers}} -> render_roster(workers)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp render_roster(workers) do
    lines =
      Enum.map(workers, fn worker ->
        id = worker["agent_id"] || worker["id"]
        name = worker["name"] || id
        purpose = worker["purpose"] || worker["management_purpose"]

        "- #{name} (agent_id: #{id})" <>
          if(is_binary(purpose) and purpose != "",
            do: ": " <> String.slice(purpose, 0, 300),
            else: ""
          )
      end)

    "## Swarm Workers\n\nHand a Worker its work with `im_api.internal.task.create` (agent_id from this list). " <>
      "A Worker's result comes back to you in this session as a message.\n\n" <>
      Enum.join(lines, "\n")
  end

  defp plugin_section(ctx, role) do
    tenant = ctx[:tenant_id] || ctx[:salix_tenant_id]
    group = ctx[:group_id] || ctx[:salix_group_id]

    with true <- role == "router",
         {:ok, catalog} <- SalixAgent.PluginCatalog.fetch(tenant, group),
         %{} = payload <- SalixAgent.PluginCatalogContext.full_payload(catalog),
         content when is_binary(content) <- payload["content"] || payload[:content] do
      "## Plugins\n\n" <> content
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc false
  def cmft_contract(role, ctx, target_kind) do
    disabled = MapSet.new(ToolPolicy.role_disabled_tools(role))

    base = """
    ## Comma Machine for Teams (CMFT) runtime

    You run on this Swarm's CMFT machine, not in the Comma cloud. Messages from every channel (Slack, Feishu, Lark, QQ, Telegram, Comma chats), schedules, heartbeats, meetings, button callbacks and Worker results arrive in this one session. Each message carries `metadata`: `event_kind`, `source_message_id`, `conversation_id`, `trusted_origin` (the exact channel coordinates it came from) and `attachments`.

    Nothing you write in this session reaches anyone by itself. To answer, call the CFT MCP tools explicitly:
    - Comma chat: `im_api.internal.send_message` with the message's `conversation_id`.
    - Slack, Feishu, Lark, QQ or Telegram: that provider's `im_api.<provider>.*` reply or send tool, with the coordinates of `trusted_origin`.
    - Interactive cards: `ui.create`. Sign-in requests: `oauth.request_authorization`, posted in the chat that asked.
    You may stay silent when a message needs no answer (for example a heartbeat with nothing to report, or a message not addressed to you). Answer each message where it came from, once.

    Tools: `tools/list` shows the core tools. Every other tool you are allowed is reachable without loss: find it with `cft_tool_search` (by words or a category such as `im_api.slack`), read its exact schema with `cft_tool_help`, and call it with `cft_tool_call` (`name`, `arguments`). Files: `cft_vfs_read` reads a file of your workspace or an inbound attachment (`attachments[].vfs_path`); `cft_vfs_write` writes a text or base64 file and returns its `path` and `file_ref` for `im_api.*` file sends and `ui.create`. Tools you are not allowed are not found and cannot be called.
    """

    role_part =
      if role == "worker" do
        "\nYou are a Worker. This session is one Task of yours. Report the Task's result with the Task tools you were told to use (for Triage, `im_api.internal.triage.complete`); do not post to channels the Task did not name."
      else
        "\nYou are the Swarm's Router: one continuous session for the whole Swarm. Keep each conversation's thread apart by its `conversation_id` and `trusted_origin`."
      end

    workspace_part =
      if target_kind == :workspace do
        "\n\nThis machine is the team's own Monoid workspace. Its native `chat_create` and `station_task` start work inside the workspace only: nothing they produce reaches CFT or a channel unless you send it with `im_api.*`. CFT Workers (" <>
          if(ctx[:cmft_workspace_mode] == "workers_only",
            do: "they run here; the Router stays in the Comma cloud",
            else: "they run here too, each in its own session"
          ) <>
          ") are started only with `im_api.internal.task.create`. Never create a CFT Task from a workspace chat that a CFT Task started, and never forward a message back to the channel it came from as a new inbound message: that loops."
      else
        ""
      end

    disabled_part =
      if MapSet.size(disabled) == 0,
        do: "",
        else: "\n\nNot available to your role: " <> Enum.join(Enum.sort(disabled), ", ") <> "."

    String.trim_trailing(base) <> role_part <> workspace_part <> disabled_part
  end

  # A managed station runs the Swarm's configured runtime, `claude` by
  # default. A bound Monoid workspace keeps its own default runtime and model
  # unless the Swarm names one.
  defp runtime_model(record, ctx, target_kind) do
    config = ctx[:cmft_config] || %{}
    binding_model = get_in(record, ["station_binding", "model"]) || %{}
    configured = Enum.find([config["runtime"], binding_model["provider"]], &(&1 in @runtimes))

    runtime =
      cond do
        configured -> configured
        target_kind == :workspace -> nil
        true -> @default_runtime
      end

    model = present(config["model"]) || present(binding_model["model"])
    effort = present(config["effort"]) || present(binding_model["reasoning_effort"])
    {runtime, model, effort}
  end

  defp present(v) when is_binary(v) and v != "", do: v
  defp present(_), do: nil

  defp digest_rev(text) do
    <<rev::unsigned-integer-size(48), _::binary>> = :crypto.hash(:sha256, text)
    rev
  end
end
