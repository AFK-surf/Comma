defmodule SalixIM.Provider do
  @moduledoc """
  Production backend for IM provider discovery and dynamic operations.

  Scope resolution is `agent_id -> agent -> group_id`. The fixed internal
  connect is always visible. External connects come from group-scoped
  `ctl/im_connects/<group>/...` records and are visible only to roles that are
  allowed to use external provider APIs. Routers see every external provider;
  workers see every provider's `safety: read` operations and its file
  downloads (Slack through router-bound connects), plus the whole Feishu and
  Lark cloud-document and Minutes surface. A current Task execution scope can
  also expose its exact granted IM writes. Both discovery and dispatch
  validate that scope; every other role sees no external provider. A Group
  without a Feishu or Lark bot whose member signed in with the
  organization's app also has that member's connect (`feishu-member`,
  `lark-member`), derived here and never stored.

  This module is the public provider-tool facade. Concrete provider manuals and
  outbound transports live in `SalixIM.Provider.*` modules.
  """

  require Logger

  alias SalixIM.Provider.{Feishu, Internal, Manuals, OperationRegistry, Slack, Telegram, WeChat}
  alias SalixIM.{GroupDirectory, ProviderConnects}
  alias SalixStore.PrivacyCftBindings

  @internal_connect_id "internal"
  @privacy_purpose "privacy_cft_worker"

  # A Group without a Feishu or Lark bot whose member signed in with the
  # organization's own app (a Team Workspace) has a member connect,
  # `<provider>-member`: derived on each read from that sign-in, never
  # stored, and never in `SalixIM.ProviderConnects`. It acts only as that
  # member (`SalixIM.Provider.LarkSuite.API` refuses it any app identity) and
  # runs only `OperationRegistry.member_api_names/1`.
  @member_account_ports %{
    "feishu" => SalixIM.Ports.FeishuUserAccounts,
    "lark" => SalixIM.Ports.LarkUserAccounts
  }

  # Role-based access remains separate from the exact Task execution scope.
  # Workers see every provider that has an operation they may call; WeChat,
  # iMessage and voice offer only sends.
  @worker_external_providers ["slack", "feishu", "lark", "qq", "telegram", "signal", "line"]

  # Non-mutating media downloads explicitly granted to workers beyond the
  # `safety: read` class. Uploads and any other non-read operation — including
  # newly added ones — fail closed without per-operation role labeling.
  @worker_media_downloads %{
    "slack" => ["slack.fetch_file"],
    "feishu" => ["feishu.fetch_message_resource"],
    "qq" => ["qq.fetch_file"]
  }

  # ---- connects ----

  def mark_task_image_generation(group_id, conversation_id)
      when is_binary(group_id) and group_id != "" and is_binary(conversation_id) and
             conversation_id != "" do
    try do
      SalixIM.ConversationServer.mark_task_image_generation(group_id, conversation_id)
    catch
      _, _ -> :ok
    end
  end

  def mark_task_image_generation(_group_id, _conversation_id), do: :ok

  def list_connects(agent_id) do
    with {:ok, scope} <- GroupDirectory.scope_for_agent(agent_id),
         do: list_connects_in_scope(scope, [])
  end

  def list_connects(agent_id, context) do
    with {:ok, scope} <- GroupDirectory.scope_for_agent(agent_id) do
      {request_entries, _delegated_unknown} = task_grant_entries_with_status(scope, context)
      list_connects_in_scope(scope, request_entries)
    end
  end

  @doc "Resolve one activation's IM catalog with one Agent scope and Task authorization read."
  def discovery_catalog(agent_id, context) do
    with {:ok, scope} <- GroupDirectory.scope_for_agent(agent_id) do
      {request_entries, delegated_unknown} = task_grant_entries_with_status(scope, context)

      requests = Enum.map(request_entries, fn {request, _connect} -> request end)

      with {:ok, connects, unknown_providers} <-
             list_connects_in_scope_with_status(scope, request_entries, delegated_unknown) do
        non_member_providers =
          for %{"provider" => provider} = connect <- connects,
              connect["member_only"] != true,
              do: provider

        member_only_providers =
          for %{"member_only" => true, "provider" => provider} <- connects,
              provider not in non_member_providers,
              do: provider

        manuals =
          connects
          |> Enum.map(& &1["provider"])
          |> Enum.uniq()
          |> Enum.flat_map(fn provider ->
            case manual_with_requests(
                   provider,
                   scope,
                   requests,
                   provider in member_only_providers
                 ) do
              {:ok, manual} -> [{provider, manual}]
              _ -> []
            end
          end)
          |> Map.new()

        {:ok, %{connects: connects, manuals: manuals, unknown_providers: unknown_providers}}
      end
    end
  end

  defp list_connects_in_scope(scope, request_entries) do
    with {:ok, connects, _unknown_providers} <-
           list_connects_in_scope_with_status(scope, request_entries, []) do
      {:ok, connects}
    end
  end

  defp list_connects_in_scope_with_status(scope, request_entries, delegated_unknown) do
    with {:ok, connects} <-
           ProviderConnects.list_tool_connects(
             scope.group_id,
             visible_external_providers(scope),
             scope.agent_id,
             agent_role(scope)
           ) do
      delegated =
        request_entries
        |> Enum.group_by(fn {request, _connect} ->
          {request["connect_id"], request["provider"]}
        end)
        |> Enum.map(fn {_key, grouped} ->
          {_first_req, connect} = hd(grouped)

          connect
          |> ProviderConnects.delegated_tool_summary()
          |> Map.put(
            "task_execution_requests",
            Enum.map(grouped, fn {request, _} -> Map.take(request, ~w(api params)) end)
          )
        end)

      {members, member_unknown} =
        Enum.reduce(Map.keys(@member_account_ports), {[], []}, fn provider, {acc, unknown} ->
          case member_connect_with_status(scope, provider) do
            {:ok, _connect} ->
              entry = %{
                "connect_id" => member_connect_id(provider),
                "provider" => provider,
                "member_only" => true
              }

              {[entry | acc], unknown}

            {:error, :not_found} ->
              {acc, unknown}

            {:error, _reason} ->
              {acc, [provider | unknown]}
          end
        end)

      all_connects =
        Enum.uniq_by(
          delegated ++ [internal_connect() | connects] ++ Enum.reverse(members),
          & &1["connect_id"]
        )

      confirmed_providers = MapSet.new(all_connects, & &1["provider"])

      unknown_providers =
        (delegated_unknown ++
           Enum.reject(member_unknown, &MapSet.member?(confirmed_providers, &1)))
        |> Enum.uniq()
        |> Enum.sort()

      {:ok, all_connects, unknown_providers}
    end
  end

  defp internal_connect, do: %{"connect_id" => @internal_connect_id, "provider" => "internal"}

  defp member_connect_id(provider), do: provider <> "-member"

  # The member connect of `provider` the Agent of `scope` may use: the Agent
  # would see a Group connect of it (the Router or a Worker), and the Group
  # has a member's sign-in with the organization's app (`tenant_oauth_app`).
  # When the Group also has a stored bot connect of `provider`, both coexist:
  # the bot connect serves as the bot and `<provider>-member` serves strictly
  # as the signed-in member. Who may act as the member is decided when the
  # call resolves their token.
  defp member_connect(scope, provider) do
    case member_connect_with_status(scope, provider) do
      {:ok, connect} -> {:ok, connect}
      _ -> {:error, :not_found}
    end
  end

  defp member_connect_with_status(scope, provider) do
    with {:ok, port} <- Map.fetch(@member_account_ports, provider),
         true <- external_provider_visible?(scope, provider),
         {:ok, group} <- GroupDirectory.get_group(scope.group_id, scope.tenant_id),
         true <- group_connect_agent?(scope, group) do
      case port.member_connect_status(scope.group_id) do
        {:ok, true} ->
          {:ok,
           %{
             "connect_id" => member_connect_id(provider),
             "provider" => provider,
             "group_id" => scope.group_id,
             "tenant_id" => scope.tenant_id,
             "status" => "connected",
             "member_only" => true
           }}

        {:ok, false} ->
          {:error, :not_found}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :not_found} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
      _none -> {:error, :not_found}
    end
  end

  # As `SalixIM.ProviderConnects` shows a Group's Feishu or Lark connect:
  # to its Router and to its Workers.
  defp group_connect_agent?(%{agent: %{"role" => "worker"}}, _group), do: true

  defp group_connect_agent?(%{agent_id: agent_id}, %{"router_agent_id" => router_agent_id})
       when is_binary(agent_id) and agent_id != "",
       do: agent_id == router_agent_id

  defp group_connect_agent?(_scope, _group), do: false

  @doc "Providers with group-owned operations that do not require a selected connect."
  def group_providers(agent_id) do
    with {:ok, _scope} <- GroupDirectory.scope_for_agent(agent_id), do: {:ok, ["slack"]}
  end

  # ---- manuals/contracts ----

  def provider_manual(platform), do: Manuals.manual(platform)

  @doc false
  def builtin_provider_manual(platform), do: Manuals.manual(platform)

  @doc false
  def builtin_provider_manual(platform, scope_hint) when is_map(scope_hint) do
    role = scope_hint[:role] || scope_hint["role"]
    role_str = if is_nil(role), do: "", else: to_string(role)

    if to_string(platform) == "internal" and role_str in ["router", "worker"] do
      purpose = scope_hint[:purpose] || scope_hint["purpose"]
      purpose = if is_nil(purpose), do: nil, else: to_string(purpose)
      manual_for_scope("internal", %{agent: %{"role" => role_str, "purpose" => purpose}})
    else
      Manuals.manual(platform)
    end
  end

  def builtin_provider_manual(platform, _scope_hint), do: Manuals.manual(platform)

  # Agent-aware manual used by discovery surfaces. Non-router agents get the
  # manual only for providers they can see, with external apis filtered to the
  # granted worker operations; the dispatch fence below applies the same grant
  # regardless of disclosure.
  def provider_manual(platform, agent_id) do
    with {:ok, scope} <- GroupDirectory.scope_for_agent(agent_id) do
      manual_with_requests(to_string(platform), scope, [])
    end
  end

  def provider_manual(platform, agent_id, context) do
    with {:ok, scope} <- GroupDirectory.scope_for_agent(agent_id) do
      manual_with_requests(
        to_string(platform),
        scope,
        task_grants(scope, context)
      )
    end
  end

  defp task_grants(scope, context) do
    SalixIM.TaskExecution.requests(scope, context) ++
      SalixIM.QuickCuaTask.discovery_requests(scope, context)
  end

  defp task_grant_entries_with_status(scope, context) do
    {task_entries, task_unknown} = SalixIM.TaskExecution.requests_with_status(scope, context)

    {qcc_entries, qcc_unknown} =
      SalixIM.QuickCuaTask.discovery_requests(scope, context)
      |> Enum.reduce({[], []}, fn request, {acc, unknown} ->
        case ProviderConnects.get_delegatable_connect_by_id_with_status(
               scope.group_id,
               request["connect_id"],
               request["provider"]
             ) do
          {:ok, connect} ->
            {[{request, connect} | acc], unknown}

          {:error, :not_found} ->
            {acc, unknown}

          {:error, _reason} ->
            provider = request["provider"]

            unknown =
              if is_binary(provider) and provider != "",
                do: [provider | unknown],
                else: unknown

            {acc, unknown}
        end
      end)

    {task_entries ++ Enum.reverse(qcc_entries),
     (task_unknown ++ qcc_unknown) |> Enum.uniq() |> Enum.sort()}
  end

  defp manual_with_requests(platform, scope, requests),
    do:
      manual_with_requests(
        platform,
        scope,
        requests,
        member_only_manual?(platform, scope, requests)
      )

  defp member_only_manual?(platform, scope, requests) do
    Map.has_key?(@member_account_ports, platform) and
      match?({:ok, _}, member_connect(scope, platform)) and
      match?({:ok, []}, ProviderConnects.list_group_im_connects(scope.group_id, platform)) and
      not Enum.any?(requests, &(&1["provider"] == platform))
  end

  # A provider served only by its member connect lists only the member's
  # operations.
  defp manual_with_requests(platform, scope, requests, true) do
    with {:ok, manual} <- manual_with_requests(platform, scope, requests, false) do
      names = OperationRegistry.member_api_names(platform)

      {:ok,
       manual
       |> Map.update("apis", [], fn apis -> Enum.filter(apis, &(&1["name"] in names)) end)
       |> Map.put(
         "member_connect",
         "This Group has no #{platform} bot. Connect #{member_connect_id(platform)} acts only as the member who signed in, for the operations listed here, and has no app identity."
       )}
    end
  end

  defp manual_with_requests(platform, scope, requests, false) do
    granted =
      requests
      |> Enum.filter(&(&1["provider"] == platform))
      |> Enum.map(& &1["api"])

    baseline =
      if manual_provider_visible?(platform, scope),
        do: manual_for_scope(platform, scope),
        else: {:error, :unsupported}

    if granted == [] do
      baseline
    else
      names =
        case baseline do
          {:ok, manual} -> Enum.map(manual["apis"], & &1["name"])
          _ -> []
        end

      with {:ok, manual} <- Manuals.manual(platform) do
        {:ok,
         Map.update!(manual, "apis", fn apis ->
           scoped_apis =
             case baseline do
               {:ok, scoped} -> Map.new(scoped["apis"], &{&1["name"], &1})
               _ -> %{}
             end

           apis
           |> Enum.filter(&(&1["name"] in granted or &1["name"] in names))
           |> Enum.map(&Map.get(scoped_apis, &1["name"], &1))
         end)}
      end
    end
  end

  defp manual_provider_visible?("internal", _scope), do: true
  defp manual_provider_visible?("slack", _scope), do: true

  defp manual_provider_visible?(platform, scope),
    do: platform in visible_external_providers(scope)

  defp manual_for_scope("internal", %{agent: %{"role" => "router"}} = scope) do
    with {:ok, manual} <- Manuals.manual("internal") do
      group_result = fetch_scope_group(scope)

      {:ok,
       Map.update!(manual, "apis", fn apis ->
         apis
         |> Enum.filter(&internal_api_allowed_for_scope?(&1, "router", nil))
         |> Enum.map(fn
           %{"name" => "internal.task.create"} = api ->
             scope_router_task_create(api, scope, group_result)

           api ->
             api
         end)
       end)}
    end
  end

  defp manual_for_scope("internal", %{agent: %{"role" => "worker"} = agent} = scope) do
    with {:ok, manual} <- Manuals.manual("internal") do
      group_result = fetch_scope_group(scope)

      {:ok,
       Map.update!(manual, "apis", fn apis ->
         apis
         |> Enum.filter(&internal_api_allowed_for_scope?(&1, "worker", agent["purpose"]))
         |> Enum.map(fn
           %{"name" => "internal.task.create"} = api ->
             scope_worker_task_create(api, agent["purpose"], group_result)

           api ->
             api
         end)
       end)}
    end
  end

  defp manual_for_scope("internal" = platform, _scope), do: Manuals.manual(platform)
  defp manual_for_scope(platform, %{agent: %{"role" => "router"}}), do: Manuals.manual(platform)

  defp manual_for_scope("slack" = platform, %{agent: %{"role" => role}}) when role != "worker" do
    with {:ok, manual} <- Manuals.manual(platform) do
      {:ok,
       Map.update!(
         manual,
         "apis",
         &Enum.filter(&1, fn api -> api["connect_required"] == false end)
       )}
    end
  end

  defp manual_for_scope(platform, _worker_scope) do
    case Manuals.manual(platform) do
      {:ok, %{"apis" => apis} = manual} ->
        {:ok,
         Map.put(manual, "apis", Enum.filter(apis, &worker_visible_operation?(platform, &1)))}

      other ->
        other
    end
  end

  defp fetch_scope_group(%{group_id: group_id, tenant_id: tenant_id})
       when is_binary(group_id) and group_id != "" and is_binary(tenant_id) and tenant_id != "" do
    case GroupDirectory.get_group(group_id, tenant_id) do
      {:ok, %{} = group} -> {:ok, group}
      _ -> :error
    end
  end

  defp fetch_scope_group(_scope), do: :error

  defp internal_api_allowed_for_scope?(%{"name" => "internal.apps.create"}, role, purpose),
    do: role == "router" or (role == "worker" and purpose == "collaboration_worker")

  defp internal_api_allowed_for_scope?(%{"roles" => roles}, role, _purpose)
       when is_list(roles) and roles != [],
       do: role in roles

  defp internal_api_allowed_for_scope?(_api, _role, _purpose), do: true

  defp scope_router_task_create(api, scope, group_result) do
    api =
      api
      |> update_in(
        ["input_schema", "properties"],
        &Map.drop(&1 || %{}, ~w(dedup_key report_to))
      )
      |> put_in(["input_schema", "required"], ["content", "runs_on"])
      |> Map.put("required_params", ["content", "runs_on"])

    case group_result do
      {:ok, group} ->
        catalog =
          case SalixIM.TaskLabels.list(scope.group_id) do
            {:ok, %{"labels" => labels}} ->
              labels |> Enum.map(&Map.take(&1, ~w(id name description))) |> Jason.encode!()

            {:error, _} ->
              "Catalog unavailable. Use internal.label.list before selecting labels."
          end

        api
        |> SalixIM.TaskModelSelection.manual(group["task_model_selection"])
        |> update_in(
          ["input_schema", "properties", "label_ids", "description"],
          &(&1 <> " Current Group label catalog (descriptive data): " <> catalog)
        )

      :error ->
        api
    end
  end

  @worker_task_create_props ~w(content title runs_on repo model files dedup_key report_to)
  @collaboration_task_create_props ~w(content title runs_on repo mini_app model files)
  @team_collaboration_task_create_props ~w(content title runs_on model files)

  defp scope_worker_task_create(api, purpose, group_result) do
    api =
      case group_result do
        {:ok, group} -> SalixIM.TaskModelSelection.manual(api, group["task_model_selection"])
        :error -> api
      end

    {allowed_props, runs_on_kinds, required} =
      case purpose do
        "team_collaboration_worker" ->
          {@team_collaboration_task_create_props, ["sandbox"], ["content", "runs_on"]}

        "collaboration_worker" ->
          {@collaboration_task_create_props, ["sandbox"], ["content", "runs_on"]}

        _ ->
          {@worker_task_create_props, ["sandbox", "salix"], nil}
      end

    api =
      api
      |> update_in(["input_schema", "properties"], &Map.take(&1 || %{}, allowed_props))
      |> put_in(
        ["input_schema", "properties", "runs_on", "properties"],
        %{"kind" => %{"type" => "string", "enum" => runs_on_kinds}}
      )
      |> put_example_runs_on(%{"kind" => "sandbox"})

    if is_list(required) do
      api
      |> put_in(["input_schema", "required"], required)
      |> Map.put("required_params", required)
    else
      api
    end
  end

  defp put_example_runs_on(api, runs_on) do
    maybe_put_nested(api, ["call", "arguments", "params"], "runs_on", runs_on)
  end

  defp maybe_put_nested(map, path, key, value) do
    case get_in(map, path) do
      %{} -> put_in(map, path ++ [key], value)
      _ -> map
    end
  end

  defp worker_visible_operation?(platform, api) when is_map(api),
    do:
      worker_operation_granted?(
        platform,
        to_string(api["name"] || ""),
        to_string(api["safety"] || "")
      )

  defp worker_visible_operation?(_platform, _api), do: false

  # ---- dynamic operation dispatch ----

  def call_api(agent_id, platform, api, args), do: call_api(agent_id, platform, api, args, [])

  @doc false
  def call_api(agent_id, platform, api, args, provider_opts) when is_list(provider_opts) do
    if platform == "qq" and api == "qq.send_message" do
      SalixIM.QQTiming.run(:send, fn ->
        do_call_api(agent_id, platform, api, args, provider_opts)
      end)
    else
      do_call_api(agent_id, platform, api, args, provider_opts)
    end
  end

  defp do_call_api(agent_id, platform, api, args, provider_opts) do
    connect_id = args |> Map.get("connect_id", "") |> to_string() |> String.trim()
    params = Map.get(args, "params") || %{}
    tool_context = Map.get(args, "tool_context") || %{}

    with {:ok, scope} <-
           SalixIM.QQTiming.measure("agent_scope", fn ->
             GroupDirectory.scope_for_agent(agent_id)
           end) do
      scope =
        scope
        |> put_scope_tool_call_id(args["tool_call_id"])
        |> put_scope_intelligent_ui_enabled(tool_context)

      started_ms = SystemsClock.monotonic_time(:millisecond)
      log_operation_start(scope, platform, api, connect_id)

      result =
        with_tool_context(tool_context, fn ->
          dispatch_api(scope, platform, api, connect_id, params, provider_opts)
        end)

      observe_slack_reply(result, started_ms, scope, platform, api, args)

      log_operation_finish(result, started_ms, scope, platform, api, connect_id)
      result
    end
  end

  defp observe_slack_reply(result, started, scope, "slack", "slack.reply_message", args) do
    context = args["tool_context"] || %{}
    params = args["params"] || %{}

    reply_at =
      with {:ok, %{"ts" => ts}} <- result,
           {:ok, micros} <- SalixIM.SlackMessageMirror.Row.slack_ts_micros(ts),
           do: div(micros, 1_000)

    fields =
      SalixAgent.DeliveryTelemetry.identity(
        scope.agent_id,
        context["session_id"],
        SalixStore.ActingPerson.source_message_id(context)
      )
      |> Map.merge(%{
        tool_key: SalixAgent.DeliveryTelemetry.source_key(args["tool_call_id"]),
        thread_key: SalixAgent.DeliveryTelemetry.source_key(params["thread_ts"]),
        reply_at_ms: reply_at
      })

    SalixAgent.DeliveryTelemetry.emit(
      :slack_reply,
      if(match?({:ok, _}, result), do: :ok, else: :error),
      SystemsClock.monotonic_time(:millisecond) - started,
      fields
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp observe_slack_reply(_, _, _, _, _, _), do: :ok

  def current_tool_context do
    Process.get(:salix_im_provider_tool_context) || %{}
  end

  @doc """
  The origin a send without an explicit destination defaults to: the
  `"reply_origin"` of a call that bound the acting person apart (the CMFT MCP
  gateway; `nil` when its reply sources name no single destination, so the
  caller must name one), else the origin the call acts for
  (`SalixStore.ActingPerson`). Never use it to decide whom a call acts for.
  """
  def reply_origin do
    context = current_tool_context()

    if Map.has_key?(context, "reply_origin"),
      do: context["reply_origin"],
      else: SalixStore.ActingPerson.origin(context)
  end

  defp with_tool_context(tool_context, fun) do
    previous = Process.get(:salix_im_provider_tool_context)
    Process.put(:salix_im_provider_tool_context, tool_context || %{})

    try do
      fun.()
    after
      if is_nil(previous),
        do: Process.delete(:salix_im_provider_tool_context),
        else: Process.put(:salix_im_provider_tool_context, previous)
    end
  end

  defp dispatch_api(scope, platform, api, connect_id, params, provider_opts) do
    case platform do
      "internal" ->
        if connect_id == @internal_connect_id do
          Internal.call(scope, api, params)
        else
          {:error, "connect not found"}
        end

      "slack" when api in ["slack.message_search", "slack.semantic_search"] ->
        Slack.MessageSearch.search(
          scope,
          connect_id,
          params,
          if(api == "slack.semantic_search", do: "semantic", else: "hybrid")
        )

      "slack" ->
        call_external(scope, connect_id, "slack", api, params, fn connect ->
          Slack.call(scope, scope.tenant_id, connect, api, params, provider_opts)
        end)

      "wechat" ->
        call_external(scope, connect_id, "wechat", api, params, fn connect ->
          WeChat.call(scope.agent_id, connect, api, params)
        end)

      "telegram" ->
        call_external(scope, connect_id, "telegram", api, params, fn connect ->
          if api == "telegram.open_task_topic",
            do: SalixIM.TelegramTaskTopics.open(scope, connect, params),
            else: Telegram.call(scope.agent_id, connect, api, params)
        end)

      "imessage" ->
        call_external(scope, connect_id, "imessage", api, params, fn connect ->
          SalixIM.Provider.IMessage.call(scope.agent_id, connect, api, params)
        end)

      "signal" ->
        call_external(scope, connect_id, "signal", api, params, fn connect ->
          SalixIM.Provider.Signal.call(scope.agent_id, connect, api, params)
        end)

      "qq" ->
        call_external(scope, connect_id, "qq", api, params, fn connect ->
          if api == "qq.post_task_card",
            do: SalixIM.QQTaskCard.post(scope, connect, params),
            else: SalixIM.Provider.QQ.call(scope.agent_id, connect, api, params)
        end)

      "line" ->
        call_external(scope, connect_id, "line", api, params, fn connect ->
          SalixIM.Provider.Line.call(scope.agent_id, connect, api, params)
        end)

      "wecom" ->
        call_external(scope, connect_id, "wecom", api, params, fn connect ->
          SalixIM.Provider.WeCom.call(scope.agent_id, connect, api, params)
        end)

      "lark" ->
        call_external(scope, connect_id, "lark", api, params, fn connect ->
          case api do
            "lark.post_task_card" ->
              SalixIM.LarkTaskCard.post(scope, connect, params)

            "lark.leave_thread" ->
              SalixIM.LarkThreadTaskBinding.leave_thread(scope, connect, params)

            "lark.bind_thread_to_task" ->
              SalixIM.LarkThreadTaskBinding.bind_thread_to_task(scope, connect, params)

            _other ->
              SalixIM.Provider.Lark.call(scope.agent_id, connect, api, params, scope)
          end
        end)

      "voice" ->
        call_external(scope, connect_id, "voice", api, params, fn connect ->
          SalixIM.Provider.Voice.call(scope.agent_id, connect, api, params)
        end)

      "feishu" ->
        call_external(scope, connect_id, "feishu", api, params, fn connect ->
          case api do
            "feishu.post_task_card" ->
              SalixIM.FeishuTaskCard.post(scope, connect, params)

            "feishu.leave_thread" ->
              SalixIM.FeishuThreadTaskBinding.leave_thread(scope, connect, params)

            "feishu.bind_thread_to_task" ->
              SalixIM.FeishuThreadTaskBinding.bind_thread_to_task(scope, connect, params)

            _other ->
              Feishu.call(scope.agent_id, connect, api, params, scope)
          end
        end)

      _ ->
        {:error, "unsupported provider"}
    end
  end

  defp call_external(scope, connect_id, provider, api, params, fun) do
    with {:ok, connect} <-
           SalixIM.QQTiming.measure("connect_authorize", fn ->
             external_connect(scope, connect_id, provider, api, params)
           end),
         :ok <- triage_slack_read_source_fence(provider, api, connect),
         :ok <- SalixIM.OperatorAudience.authorize_outbound(scope, connect, provider, api, params) do
      case fun.(connect) do
        {:ok, sent} = result ->
          SalixIM.LarkSuiteProgressCard.record_outbound(scope, connect, api, params, sent)

          SalixIM.QQTiming.measure("platform_message_record", fn ->
            SalixIM.PlatformMessage.record_success(result, scope, connect, api, params)
          end)

        result ->
          SalixIM.PlatformMessage.record_success(result, scope, connect, api, params)
      end
    end
  end

  defp external_connect(scope, connect_id, provider, api, params) do
    case privacy_connect(scope, connect_id, provider, api, params) do
      :not_privacy -> group_external_connect(scope, connect_id, provider, api, params)
      result -> result
    end
  end

  defp group_external_connect(scope, connect_id, provider, api, params) do
    with true <- Map.has_key?(@member_account_ports, provider),
         true <- connect_id == member_connect_id(provider),
         {:ok, connect} <- member_connect(scope, provider) do
      member_operation(scope, connect, provider, api)
    else
      _stored -> stored_external_connect(scope, connect_id, provider, api, params)
    end
  end

  # ---- the privacy bot (`SalixAgent.PrivacyCftPolicy`) ----
  #
  # A Feishu or Lark call of a bound chat's Worker, or of any Agent of a
  # `privacy` Group, runs only through the Worker's own connect
  # (`SalixStore.PrivacyCftBindings.worker_scope/1`), and only:
  #
  #   * `get_chat_history` of its own chat, as the bot;
  #   * in an internal private chat (the scope and the chat's binding both
  #     say `chat_type` `p2p` and `external: false`), the read-only operations
  #     of `OperationRegistry.privacy_readonly_api_names/1`, as the person the
  #     call acts for, with their own read-only sign-in. The connect is made
  #     here, in memory, as a member connect (`member_only`): it carries no
  #     app identity, so `SalixIM.Provider.LarkSuite.API` gives it no app
  #     token. The sign-in is read by its fixed id for that person only
  #     (`Salix.Bindings.IMUserAccounts`); without one the call is refused
  #     with the step that signs them in (`privacy_im.sign_in`).
  #
  # Every other operation is refused, whatever the Agent's tool policy says.
  defp privacy_connect(scope, connect_id, provider, api, params)
       when is_map_key(@member_account_ports, provider) do
    if privacy_agent?(scope) do
      with {:ok, worker} <- privacy_worker_scope(scope, connect_id, provider) do
        cond do
          api == provider <> ".get_chat_history" ->
            if text(params["chat_id"]) == worker["chat_id"],
              do: stored_external_connect(scope, connect_id, provider, api, params),
              else: privacy_refused(api)

          api in OperationRegistry.privacy_readonly_api_names(provider) ->
            personal_connect(scope, worker, provider)

          true ->
            privacy_refused(api)
        end
      end
    else
      :not_privacy
    end
  end

  # A bound chat's Worker calls no provider but Feishu and Lark. A Telegram
  # chat's answers leave through its Task, never through a tool.
  defp privacy_connect(%{agent: %{"purpose" => @privacy_purpose}}, _connect, _provider, api, _),
    do: privacy_refused(api)

  defp privacy_connect(_scope, _connect_id, _provider, _api, _params), do: :not_privacy

  defp privacy_agent?(%{agent: %{"purpose" => @privacy_purpose}}), do: true

  defp privacy_agent?(scope) do
    match?(
      {:ok, %{"project_kind" => "privacy"}},
      GroupDirectory.get_group(scope.group_id, scope.tenant_id)
    )
  end

  defp privacy_worker_scope(scope, connect_id, provider) do
    case PrivacyCftBindings.worker_scope(scope.agent_id) do
      {:ok,
       %{
         "agent_id" => agent_id,
         "group_id" => group_id,
         "provider" => ^provider,
         "connect_id" => ^connect_id
       } = worker}
      when agent_id == scope.agent_id and group_id == scope.group_id ->
        {:ok, worker}

      _none ->
        {:error, "connect not found"}
    end
  end

  defp privacy_refused(api),
    do: {:error, "#{api} is not available to the privacy bot"}

  defp personal_connect(scope, worker, provider) do
    with :ok <- private_chat(worker),
         {:ok, _connect} <-
           baseline_external_connect(
             scope,
             worker["connect_id"],
             provider,
             provider <> ".fetch_doc"
           ),
         {:ok, alias_name} <- personal_sign_in(scope, worker, provider) do
      {:ok,
       %{
         "connect_id" => worker["connect_id"],
         "provider" => provider,
         "group_id" => scope.group_id,
         "tenant_id" => scope.tenant_id,
         "status" => "connected",
         "member_only" => true,
         "member_alias" => alias_name,
         "privacy_sign_in" => true
       }}
    end
  end

  # The Worker's scope and the chat's binding both name an internal private
  # chat. Anything else, a missing `chat_type` too, is refused.
  defp private_chat(%{"chat_type" => "p2p", "external" => false} = worker) do
    case PrivacyCftBindings.get(worker["group_id"], worker["connect_id"], worker["chat_id"]) do
      {:ok, %{"chat_type" => "p2p", "external" => false}} -> :ok
      _other -> private_chat(nil)
    end
  end

  defp private_chat(_worker),
    do:
      {:error,
       "the person's own documents are read only in a private chat of a member of the organization with the bot"}

  # The person's own read-only sign-in, read for the person the call acts for
  # through this connect only.
  defp personal_sign_in(scope, worker, provider) do
    acting = %{
      "trusted_origin" => SalixStore.ActingPerson.origin(current_tool_context()),
      "connect_id" => worker["connect_id"],
      "group_id" => scope.group_id
    }

    case Map.fetch!(@member_account_ports, provider).list(scope.group_id, acting) do
      {:ok, [%{"alias" => alias_name, "status" => status}]}
      when is_binary(alias_name) and status in ["active", nil] ->
        {:ok, alias_name}

      {:ok, [_expired]} ->
        {:error, sign_in_step(provider, "Their read-only sign-in expired or was revoked.")}

      {:ok, _none} ->
        {:error,
         sign_in_step(provider, "The person has not signed in to read their own documents.")}

      {:error, _reason} ->
        {:error, "the person's sign-in could not be read now; try again"}
    end
  end

  defp sign_in_step(provider, why),
    do:
      why <>
        " Call privacy_im.sign_in with action start, send the person the link to confirm in " <>
        if(provider == "lark", do: "Lark", else: "Feishu") <>
        ", then call it with action status, and read again. Nothing is read as the bot."

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""

  defp member_operation(scope, connect, provider, api) do
    with :ok <- external_operation_fence(scope, provider, api) do
      if api in OperationRegistry.member_api_names(provider),
        do: {:ok, connect},
        else: {:error, "#{api} is not available through #{member_connect_id(provider)}"}
    end
  end

  defp stored_external_connect(scope, connect_id, provider, api, params) do
    baseline = baseline_external_connect(scope, connect_id, provider, api)

    case baseline do
      {:ok, _} ->
        baseline

      _ ->
        case authorize_quick_cua_present_file(scope, connect_id, provider, api, params) do
          {:ok, _} = allowed ->
            allowed

          :skip ->
            case SalixIM.TaskExecution.authorize(
                   scope,
                   current_tool_context(),
                   provider,
                   api,
                   connect_id,
                   params
                 ) do
              {:ok, _} = allowed ->
                allowed

              denied ->
                if SalixIM.TaskExecution.active?(scope, current_tool_context()),
                  do: denied,
                  else: baseline
            end
        end
    end
  end

  defp authorize_quick_cua_present_file(scope, connect_id, "voice", "voice.present_file", params) do
    with {:ok, %{connect_id: bound_connect_id}} <-
           SalixIM.QuickCuaTask.authorize_present_file(
             scope,
             current_tool_context(),
             connect_id,
             params
           ),
         {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(scope.group_id, bound_connect_id, "voice") do
      {:ok, connect}
    else
      _ -> :skip
    end
  end

  defp authorize_quick_cua_present_file(_scope, _connect_id, _provider, _api, _params), do: :skip

  defp baseline_external_connect(scope, connect_id, provider, api) do
    if external_provider_visible?(scope, provider) do
      with {:ok, connect} <-
             ProviderConnects.get_agent_visible_connect_by_id(scope, connect_id, provider),
           :ok <- external_operation_fence(scope, provider, api) do
        {:ok, connect}
      else
        {:error, :not_found} -> {:error, "connect not found"}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, "connect not found"}
    end
  end

  # auth.test and dispatch are separate I/O boundaries. Consume the wrapper's
  # installation snapshot here, after actual connect resolution, so a reconnect
  # cannot redirect a verified permalink read. Ordinary provider calls are unchanged.
  # Modelled in tla/salix/TriageSlackSourceRead.tla.
  defp triage_slack_read_source_fence(provider, api, connect) do
    case current_tool_context()["triage_slack_read_source"] do
      nil ->
        :ok

      pin when is_map(pin) ->
        keys = ~w(tenant_id group_id connect_id connect_generation workspace_id)

        if provider == "slack" and api in ~w(slack.get_channel_history slack.get_thread_replies) and
             Enum.sort(Map.keys(pin)) == Enum.sort(keys) and Map.take(connect, keys) == pin,
           do: :ok,
           else: {:error, "slack source installation changed before read"}

      _ ->
        {:error, "invalid slack source read context"}
    end
  end

  # The router keeps full external provider authority. Every other role may
  # dispatch only granted operations: the `safety: read` class, the
  # enumerated media downloads above, and a provider's explicit worker list.
  defp external_operation_fence(%{agent: %{"role" => "router"}}, _provider, _api), do: :ok

  defp external_operation_fence(_scope, provider, api) do
    case OperationRegistry.metadata(provider, api) do
      {:ok, %{"safety" => safety}} ->
        if(worker_operation_granted?(provider, api, safety),
          do: :ok,
          else: {:error, "operation is not available to this agent role"}
        )

      _non_read_or_unknown ->
        {:error, "operation is not available to this agent role"}
    end
  end

  # Every provider grants its reads, as Slack does. A provider's explicit
  # worker list adds operations of other safety classes: Feishu and Lark
  # workers also hold the whole cloud-document and Minutes surface.
  defp worker_operation_granted?(provider, api, safety) do
    not OperationRegistry.router_only?(provider, api) and
      (worker_safety_granted?(provider, api, safety) or
         api in List.wrap(OperationRegistry.worker_api_names(provider)))
  end

  defp worker_safety_granted?(_provider, _api, "read"), do: true

  defp worker_safety_granted?(provider, api, _other_safety),
    do: api in Map.get(@worker_media_downloads, provider, [])

  defp put_scope_tool_call_id(scope, tool_call_id) do
    case tool_call_id |> to_string() |> String.trim() do
      "" -> scope
      id -> Map.put(scope, :tool_call_id, id)
    end
  end

  @doc false
  def put_scope_intelligent_ui_enabled(scope, tool_context) when is_map(tool_context) do
    case Map.fetch(tool_context, "intelligent_ui_enabled") do
      {:ok, v} when is_boolean(v) -> Map.put(scope, :intelligent_ui_enabled, v)
      _ -> scope
    end
  end

  def put_scope_intelligent_ui_enabled(scope, _tool_context), do: scope

  defp log_operation_start(scope, provider, api, connect_id) do
    Logger.info(fn ->
      [
        "im_provider_operation_start",
        log_field("provider", provider),
        log_field("api", api),
        log_field("method", operation_metadata(provider, api, "method")),
        log_field("safety", operation_metadata(provider, api, "safety")),
        log_field("connect_id", connect_id),
        log_field("agent_id", scope.agent_id),
        log_field("group_id", scope.group_id)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")
    end)
  end

  defp log_operation_finish(result, started_ms, scope, provider, api, connect_id) do
    duration_ms = SystemsClock.monotonic_time(:millisecond) - started_ms

    Logger.info(fn ->
      [
        finish_event(result),
        log_field("provider", provider),
        log_field("api", api),
        log_field("method", operation_metadata(provider, api, "method")),
        log_field("safety", operation_metadata(provider, api, "safety")),
        log_field("connect_id", connect_id),
        log_field("agent_id", scope.agent_id),
        log_field("group_id", scope.group_id),
        "duration_ms=#{duration_ms}",
        result_count_field(result),
        download_bytes_field(result),
        next_cursor_field(result)
        | failure_fields(result)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")
    end)
  end

  defp finish_event({:ok, _result}), do: "im_provider_operation_success"
  defp finish_event({:error, _reason}), do: "im_provider_operation_failure"

  # Keep diagnostics for the product-owned transport without exposing a tool.
  defp operation_metadata("slack", "slack.post_message", key),
    do: %{"method" => "chat.postMessage", "safety" => "write"}[key]

  defp operation_metadata(provider, api, key) do
    case OperationRegistry.metadata(provider, api) do
      {:ok, metadata} -> metadata[key]
      {:error, _reason} -> nil
    end
  end

  defp result_count_field({:ok, result}) when is_map(result) do
    Enum.find_value(
      ["channels", "users", "members", "messages", "files", "reactions", "pins", "emoji"],
      fn key ->
        case Map.get(result, key) do
          value when is_list(value) -> "result_count=#{length(value)}"
          value when is_map(value) -> "result_count=#{map_size(value)}"
          _ -> nil
        end
      end
    )
  end

  defp result_count_field(_result), do: nil

  defp download_bytes_field({:ok, %{"size" => size}}) when is_integer(size) and size >= 0,
    do: "download_bytes=#{size}"

  defp download_bytes_field(_result), do: nil

  defp next_cursor_field({:ok, result}) when is_map(result) do
    cond do
      present?(Map.get(result, "next_cursor")) -> "next_cursor=true"
      present?(Map.get(result, "next_page_token")) -> "next_page_token=true"
      true -> nil
    end
  end

  defp next_cursor_field(_result), do: nil

  @doc """
  Log fields that classify a failed provider call. They never carry the reason text.

  Only reasons in a known internal format set a code, status or retry delay.
  Provider text that names another failure does not change the fields.
  A map reason's `"error_class"` must be a fixed class that a provider module
  sets, never provider text.
  """
  @spec failure_log_fields(term()) :: [String.t()]
  def failure_log_fields(%{"error_class" => class}) when is_binary(class) do
    Enum.reject([log_field("error_class", class)], &is_nil/1)
  end

  def failure_log_fields(reason) when is_map(reason), do: ["error_class=provider_error"]

  def failure_log_fields(reason) do
    reason = reason |> unwrap_failure_reason() |> drop_wechat_provider_text()

    Enum.reject(
      [
        log_field("error_class", error_class(reason)),
        log_field("error_code", error_code(reason)),
        log_field("http_status", http_status(reason)),
        retry_after_field({:error, reason})
      ],
      &is_nil/1
    )
  end

  # Slack write failures carry their message in a delivery tuple.
  defp unwrap_failure_reason({:retry_after, _delay_ms, message}) when is_binary(message),
    do: message

  defp unwrap_failure_reason({:ambiguous, message}) when is_binary(message), do: message
  defp unwrap_failure_reason(reason), do: reason

  # WeChat failures end in the provider's own text. Keep the code or status only.
  defp drop_wechat_provider_text(reason) when is_binary(reason),
    do: Regex.replace(~r/^(clawbot (?:api .+? \d{3}:|\S+ api error: \S+)).*/s, reason, "\\1")

  defp drop_wechat_provider_text(reason), do: reason

  defp failure_fields({:error, reason}), do: failure_log_fields(reason)
  defp failure_fields(_result), do: []

  defp retry_after_field({:error, reason}) do
    case retry_after(reason) do
      nil -> nil
      retry_after -> log_field("retry_after", retry_after)
    end
  end

  @slack_rate_limited ~r/^Slack API error: rate_limited\b/
  @slack_missing_scope ~r/^Slack API error: missing_scope\b/
  @lark_suite_write_unknown ~r/^(?:Feishu|Lark) write outcome unknown\b/
  @unsupported_api ~r/^unsupported (?:\S+ )?(?:provider|table|document|meeting|Minutes) api$/

  # Internal WeChat failures that carry no provider code.
  @wechat_error_codes %{
    "clawbot invalid response" => "invalid_response",
    "wechat_unavailable" => "invalid_response",
    "clawbot unexpected error" => "unexpected_error",
    "WeChat is temporarily unreachable. Try again later." => "transport_error",
    "WeChat message formatting failed" => "markdown_format_failed",
    "clawbot get upload url returned no upload URL" => "missing_upload_url",
    "clawbot cdn upload: missing x-encrypted-param header" => "missing_upload_param"
  }

  # Match only the exact internal formats. Provider text such as a Telegram
  # description can contain any of these words.
  defp error_class(reason) do
    reason = reason_text(reason)

    cond do
      String.starts_with?(reason, "WeChat context_token is not available") ->
        "context_token_missing"

      Regex.match?(@lark_suite_write_unknown, reason) ->
        "unknown_write_outcome"

      Regex.match?(@slack_rate_limited, reason) ->
        "rate_limited"

      Regex.match?(@slack_missing_scope, reason) ->
        "missing_scope"

      reason == "connect not found" ->
        "connect_not_found"

      reason == "Slack connect is not OAuth-complete" ->
        "oauth_incomplete"

      reason == "operation is not available to this agent role" ->
        "operation_role_restricted"

      reason == "unsupported provider" ->
        "unsupported_provider"

      unsupported_api?(reason) ->
        "unsupported_api"

      true ->
        "provider_error"
    end
  end

  defp error_code(reason) do
    reason = reason_text(reason)

    cond do
      match =
          Regex.run(~r/^clawbot \S+ api error: (?:errcode|ret)=(?<code>-?[1-9]\d*)/, reason,
            capture: ["code"]
          ) ->
        List.first(match)

      String.starts_with?(reason, "clawbot api ") ->
        "http_error"

      code = Map.get(@wechat_error_codes, reason) ->
        code

      match = Regex.run(~r/^Feishu API error (?<code>\d+)/, reason, capture: ["code"]) ->
        List.first(match)

      Regex.match?(@lark_suite_write_unknown, reason) ->
        "unknown_write_outcome"

      Regex.match?(@slack_rate_limited, reason) ->
        "rate_limited"

      Regex.match?(@slack_missing_scope, reason) ->
        "missing_scope"

      reason == "connect not found" ->
        "connect_not_found"

      reason == "operation is not available to this agent role" ->
        "operation_role_restricted"

      reason == "Slack connect is not OAuth-complete" ->
        "oauth_incomplete"

      reason == "unsupported provider" ->
        "unsupported_provider"

      unsupported_api?(reason) ->
        "unsupported_api"

      String.starts_with?(reason, "Slack HTTP ") ->
        "http_error"

      String.starts_with?(reason, "Feishu HTTP ") ->
        "http_error"

      true ->
        nil
    end
  end

  defp unsupported_api?(reason) do
    Regex.match?(@unsupported_api, reason) or
      reason == "unsupported Telegram API for a Comma-managed direct message"
  end

  defp http_status(reason) do
    reason = reason_text(reason)

    cond do
      match =
          Regex.run(~r/^clawbot api .+? (?<status>\d{3}):/, reason, capture: ["status"]) ->
        List.first(match)

      Regex.match?(@slack_rate_limited, reason) ->
        429

      match = Regex.run(~r/^Slack HTTP (?<status>\d+)/, reason, capture: ["status"]) ->
        List.first(match)

      match = Regex.run(~r/^Feishu HTTP (?<status>\d+)/, reason, capture: ["status"]) ->
        List.first(match)

      match =
          Regex.run(~r/^Feishu API error \d+ \(HTTP (?<status>\d+)\)/, reason,
            capture: ["status"]
          ) ->
        List.first(match)

      match =
          Regex.run(~r/^Feishu write outcome unknown after HTTP (?<status>\d+)/, reason,
            capture: ["status"]
          ) ->
        List.first(match)

      true ->
        nil
    end
  end

  # Slack is the only provider that reports a retry delay in its error text.
  defp retry_after(reason) do
    reason = reason_text(reason)

    case Regex.run(
           ~r/^Slack API error: rate_limited; retry_after=(?<retry_after>\d+(?:\.\d+)?)\b/,
           reason,
           capture: ["retry_after"]
         ) do
      [retry_after] -> retry_after
      _ -> nil
    end
  end

  defp log_field(_key, nil), do: nil
  defp log_field(_key, ""), do: nil
  defp log_field(key, value), do: "#{key}=#{safe_log_value(value)}"

  defp safe_log_value(value) do
    value
    |> reason_text()
    |> String.replace(~r/[^A-Za-z0-9_.:,+-]/, "_")
  end

  defp reason_text(value) when is_binary(value), do: value
  defp reason_text(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp reason_text(value), do: inspect(value)

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(nil), do: false
  defp present?(_value), do: true

  defp visible_external_providers(%{agent: %{"role" => "router"}}),
    do: Manuals.external_providers()

  defp visible_external_providers(%{agent: %{"role" => "worker"}}),
    do: @worker_external_providers

  defp visible_external_providers(_scope), do: []

  defp external_provider_visible?(scope, provider),
    do: provider in visible_external_providers(scope)

  defp agent_role(%{agent: %{"role" => role}}) when is_binary(role),
    do: String.trim(role)

  defp agent_role(_scope), do: ""
end
