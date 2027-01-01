defmodule SalixAgent.Tools.ImRouter do
  @moduledoc """
  IM provider discovery tools and dynamic operation dispatcher.

  Salix exposes two static IM discovery tools: `im.connects_list` and
  `im.provider_apis_list`. Provider API calls are dynamic operation ids such as
  `im_api.slack.reply_message`; their full manual is read through `help`, and
  execution goes through the shared dispatcher.

  Provider API contracts, including required params, come from the configured IM
  provider seam:
  `SystemsRuntime.get_env(:salix_agent, :im_provider_mod)` — a module implementing
  the `@behaviour` defined here (`c:list_connects/1`, `c:provider_manual/1`,
  `c:call_api/4`). No seam configured ⇒ every tool raises willow's
  tool-unavailable wording (`"control db is required"`, willow's
  `resolveIMProviderToolScope` failure).

  These tools are stable registry tools for every agent role. Connect and
  operation visibility is enforced by the provider seam at runtime: the seam
  decides which connects each agent lists and, through the optional
  role-aware `c:provider_manual/2`, which provider operations each agent
  discovers. In production the router sees every external provider, while
  workers see baseline Slack reads and any operations admitted by their current
  Task execution scope. Context-aware callbacks validate the same scope for
  discovery and dispatch.

  Salix passes `agent_id` to the seam and leaves tenant/group resolution to the
  seam implementation. Group-owned search operations resolve their group scope
  at the provider owner; other operations keep the existing connect visibility
  checks. Both paths retain the session's provider plugin policy.
  """

  @normal_auto_wait_seconds SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()
  @egress_archive_broker_key :egress_archive_reservation_broker
  @egress_archive_reservation_key :egress_archive_reservation

  @doc """
  List IM connects visible to `agent_id`. Each connect is a JSON-able map that
  MUST carry `"connect_id"` and `"provider"` (willow's summaries add
  provider-specific fields such as `"workspace_id"` / `"wechat_id"`). The seam
  decides which connects are listable (willow hid OAuth-incomplete Slack rows
  and non-connected WeChat rows) and must include willow's fixed internal
  connect (`%{"connect_id" => "internal", "provider" => "internal"}`).
  """
  @callback list_connects(agent_id :: String.t()) :: {:ok, [map()]} | {:error, term()}

  @doc """
  The provider operation manual for `platform` (willow's static
  `internalProviderManual` / `slackProviderManual` / `wechatProviderManual`
  maps). Return `{:error, :unsupported}` for unknown providers (surfaces as
  willow's `"unsupported provider"` tool error).
  """
  @callback provider_manual(platform :: String.t()) :: {:ok, map()} | {:error, term()}

  @doc """
  Optional agent-aware variant of `c:provider_manual/1` used for discovery
  surfaces (dynamic tool disclosure and `im.provider_apis_list`). Seams that
  implement it decide per agent which provider operations are listed; the
  production backend applies role-based access. The context-aware arity also
  includes current Task execution requests. Falls back to `c:provider_manual/1`
  when unimplemented.
  """
  @callback provider_manual(platform :: String.t(), agent_id :: String.t()) ::
              {:ok, map()} | {:error, term()}

  @callback group_providers(agent_id :: String.t()) :: {:ok, [String.t()]} | {:error, term()}
  @callback list_connects(String.t(), map()) :: {:ok, [map()]} | {:error, term()}
  @callback provider_manual(String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  @doc "Optional owner-resolved catalog; shares scope reads across connects and their manuals."
  @callback discovery_catalog(String.t(), map()) ::
              {:ok, %{connects: [map()], manuals: map()}} | {:error, term()}
  # Trusted producer contract: no connection, tenant, role or runtime data.
  @callback builtin_provider_manual(String.t()) :: {:ok, map()} | {:error, term()}
  @callback builtin_provider_manual(String.t(), map()) :: {:ok, map()} | {:error, term()}
  @callback mark_task_image_generation(String.t(), String.t()) ::
              :ok | {:ok, term()} | {:error, term()}

  @optional_callbacks builtin_provider_manual: 1,
                      builtin_provider_manual: 2,
                      provider_manual: 2,
                      provider_manual: 3,
                      group_providers: 1,
                      list_connects: 2,
                      discovery_catalog: 2,
                      mark_task_image_generation: 2

  @doc """
  Invoke one provider API. `args` is
  `%{"connect_id" => String.t(), "params" => map()}` — the validated target
  params object plus the target connect. Tool execution
  metadata, such as `"tool_call_id"`, may also be present for provider-owned
  idempotency. Return
  `{:ok, json_able}` (encoded as the tool content) or `{:error, message}`
  (surfaces as a tool error, e.g. willow's `"connect not found"` /
  `"unsupported provider"`).
  """
  @callback call_api(
              agent_id :: String.t(),
              platform :: String.t(),
              method :: String.t(),
              args :: map()
            ) :: {:ok, term()} | {:error, term()}

  @doc """
  Tool defs in stable registry order.
  """
  @spec defs() :: [{String.t(), String.t(), (map(), map() -> term()), pos_integer()}]
  def defs do
    [
      {"im.connects_list",
       "List IM messaging connects available to the current group. Each connect is one provider instance with provider and connect_id. This list excludes Plugins OAuth credentials and MCP bindings. For connected Slack accounts, also check oauth.list_credentials and mcp.list before concluding that Slack is not connected. Known connect_id/provider facts can be used directly.",
       &__MODULE__.list_im_connects/2, @normal_auto_wait_seconds},
      {"im.provider_apis_list",
       "List provider API operation ids exposed by Comma for a visible IM connect. callable=true means the local adapter and session policy allow dispatch; for operations with declared OAuth scopes, scope_availability reports granted, missing, or unknown for the exact connect. Slack's current API result remains authoritative for workspace features, channel access, payload validity, and permission drift. This is discovery only; known operation ids can be called directly. Use call(tool=\"help\", params={\"tool\":\"im_api.<provider>.<api>\"}) for one API's full schema.",
       &__MODULE__.provider_apis_list/2, @normal_auto_wait_seconds}
    ]
  end

  @read_conversation "im_api.internal.read_conversation"
  @task_create "im_api.internal.task.create"

  @doc false
  def internal_read_disclosure_entries(ctx), do: internal_entries(ctx, [@read_conversation])

  @doc """
  The internal operations a Worker calls from outside a round, as a Loop or
  a Task's station: the read of its Task, and the creation of child Tasks,
  in a sandbox or inside Salix, in every Group (`SalixIM.Provider.Internal`).
  """
  def internal_task_disclosure_entries(ctx),
    do: internal_entries(ctx, [@read_conversation, @task_create])

  # The providers whose manuals mark operations a background Loop may call
  # (`"loop_read" => true`). A provider joins when its manual marks one.
  @loop_read_providers ~w(feishu lark slack)

  @doc """
  The provider operations a background Loop may call: those whose builtin
  manual marks `"loop_read" => true` (`SalixAgent.Loops.Capabilities`). Every
  other provider operation, a read or not, stays out of Loops.
  """
  @spec loop_read_tool_names() :: [String.t()]
  def loop_read_tool_names do
    for provider <- @loop_read_providers,
        {:ok, %{"apis" => apis}} when is_list(apis) <- [builtin_manual(provider)],
        api <- apis,
        loop_read?(api),
        do: operation_id(provider, operation_name(api))
  end

  @doc """
  The disclosure entry of the one Loop read `tool_name` names, as the Agent of
  `ctx` discovers it now: only that provider's agent-aware manual is read,
  and the entry is there only when that manual still lists the operation for
  the Agent's role, scope and plugins and marks it `loop_read`. The caller's
  disclosure filters (purpose, guest, plugin) then apply as to any entry.
  """
  @spec loop_read_disclosure_entries(map(), String.t()) :: [map()]
  def loop_read_disclosure_entries(ctx, "im_api." <> rest = tool_name) do
    mod = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)

    with false <- is_nil(mod),
         {:ok, provider, _api} <- parse_operation(rest),
         true <- provider in @loop_read_providers,
         {:ok, %{"apis" => apis}} when is_list(apis) <- discovery_manual(mod, provider, ctx) do
      %{"apis" => Enum.filter(apis, &loop_read?/1)}
      |> manual_entries(provider, ctx)
      |> Enum.filter(&(&1["name"] == tool_name))
    else
      _ -> []
    end
  end

  def loop_read_disclosure_entries(_ctx, _tool_name), do: []

  defp loop_read?(api) when is_map(api), do: (api["loop_read"] || api[:loop_read]) == true
  defp loop_read?(_api), do: false

  defp internal_entries(ctx, names) do
    mod = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)

    if is_nil(mod) do
      []
    else
      case discovery_manual(mod, "internal", ctx) do
        {:ok, manual} ->
          manual_entries(manual, "internal", ctx)
          |> Enum.filter(&(&1["name"] in names))

        _ ->
          []
      end
    end
  end

  @doc false
  def dynamic_disclosure_entries(ctx) do
    {_status, entries, _connect_providers, _unknown_providers} =
      dynamic_disclosure_entries_with_status(ctx)

    entries
  end

  @doc false
  def dynamic_disclosure_entries_with_status(ctx) do
    mod = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    agent_id = ctx_agent_id(ctx)

    cond do
      is_nil(mod) or agent_id == "" ->
        {:unavailable, [], [], []}

      SystemsRuntime.Proc.ensure_loaded?(mod) && function_exported?(mod, :discovery_catalog, 2) ->
        case mod.discovery_catalog(agent_id, discovery_context(ctx)) do
          {:ok, %{connects: connects, manuals: manuals} = catalog} ->
            connect_providers =
              connects
              |> Enum.filter(&connect_visible_by_plugin?(ctx, &1))
              |> Enum.map(&connect_provider/1)
              |> Enum.reject(&(&1 == ""))
              |> Enum.uniq()
              |> Enum.sort()

            unknown_providers =
              catalog
              |> Map.get(:unknown_providers, [])
              |> List.wrap()
              |> Enum.map(&to_string/1)
              |> Enum.reject(&(&1 == ""))
              |> Enum.filter(&SalixAgent.PluginPolicy.visible_im_provider?(ctx, &1))
              |> Enum.uniq()
              |> Enum.sort()

            entries =
              Enum.flat_map(connect_providers, &manual_entries(Map.get(manuals, &1), &1, ctx))

            status = if Map.get(catalog, :partial?) == true, do: :unavailable, else: :ok
            {status, entries, connect_providers, unknown_providers}

          _ ->
            {:unavailable, [], [], []}
        end

      true ->
        case discovery_connects(mod, ctx) do
          {:ok, connects} when is_list(connects) ->
            connect_providers =
              connects
              |> Enum.filter(&connect_visible_by_plugin?(ctx, &1))
              |> Enum.map(&connect_provider/1)
              |> Enum.reject(&(&1 == ""))
              |> Enum.uniq()
              |> Enum.sort()

            entry_providers =
              (connect_providers ++ group_providers(mod, agent_id, ctx))
              |> Enum.uniq()
              |> Enum.sort()

            entries = Enum.flat_map(entry_providers, &dynamic_provider_entries(mod, &1, ctx))
            {:ok, entries, connect_providers, []}

          _ ->
            {:unavailable, [], [], []}
        end
    end
  end

  defp ctx_agent_id(ctx) when is_map(ctx) do
    (Map.get(ctx, :agent_id) || Map.get(ctx, "agent_id") || "")
    |> present_string()
  end

  defp ctx_agent_id(_ctx), do: ""

  defp group_providers(mod, agent_id, ctx) do
    if function_exported?(mod, :group_providers, 1) do
      case mod.group_providers(agent_id) do
        {:ok, providers} when is_list(providers) ->
          Enum.filter(providers, &SalixAgent.PluginPolicy.visible_im_provider?(ctx, &1))

        _ ->
          []
      end
    else
      []
    end
  end

  defp present_string(value) when value in [nil, ""], do: ""
  defp present_string(value), do: to_string(value)

  defp dynamic_provider_entries(mod, provider, ctx) do
    case discovery_manual(mod, provider, ctx) do
      {:ok, manual} -> manual_entries(manual, provider, ctx)
      _ -> []
    end
  end

  defp manual_entries(%{"apis" => apis}, provider, ctx) when is_list(apis) do
    apis
    |> Enum.filter(&operation_allowed?(&1, ctx))
    |> Enum.map(&dynamic_operation_entry(provider, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(& &1["name"])
  end

  defp manual_entries(_manual, _provider, _ctx), do: []

  # Discovery surfaces ask the seam for the agent-aware manual so the seam
  # decides which provider operations each agent lists. Dispatch validation
  # keeps the full manual: the seam rejects role-ineligible dispatch itself.
  defp discovery_manual(mod, provider, ctx) do
    cond do
      SystemsRuntime.Proc.ensure_loaded?(mod) && function_exported?(mod, :provider_manual, 3) ->
        mod.provider_manual(provider, ctx_agent_id(ctx), discovery_context(ctx))

      function_exported?(mod, :provider_manual, 2) ->
        mod.provider_manual(provider, ctx_agent_id(ctx))

      true ->
        mod.provider_manual(provider)
    end
  end

  defp discovery_connects(mod, ctx) do
    if SystemsRuntime.Proc.ensure_loaded?(mod) && function_exported?(mod, :list_connects, 2),
      do: mod.list_connects(ctx_agent_id(ctx), discovery_context(ctx)),
      else: mod.list_connects(ctx_agent_id(ctx))
  end

  # Session configuration is built before the per-call context exists. Resolve
  # only admitted, current origins from its envelope; never inspect content.
  defp discovery_context(%_{} = ctx), do: discovery_context(Map.from_struct(ctx))

  defp discovery_context(ctx) do
    # A call bound to nobody keeps no person: never the activation's last one.
    if Map.has_key?(ctx, :acting) or Map.has_key?(ctx, "acting") do
      provider_tool_context(ctx)
    else
      # The round configuration context carries the session's admitted source
      # ids and the current turn's trusted origins as data (the kernel answers
      # both); a per-call context still carries the messages themselves.
      origins =
        case ctx[:trusted_origins] do
          origins when is_list(origins) ->
            origins

          _ ->
            ids = List.wrap(ctx[:source_message_ids] || context_source_ids(ctx))

            List.wrap(ctx[:input_messages] || ctx[:messages] || ctx["messages"])
            |> Enum.flat_map(&SalixAgent.ToolCallProvenance.message_origins(&1, ids))
        end

      ctx
      |> SalixAgent.ToolCallProvenance.put_acting(
        origins
        |> bound_origins(ctx)
        |> SalixAgent.ToolCallProvenance.activation_acting()
      )
      |> provider_tool_context()
    end
  end

  # A caller that bound the acting person apart (`requester_source_message_ids`,
  # the CMFT MCP gateway) left the binding empty because no input is bound:
  # the other origins only place replies and grant nothing here.
  defp bound_origins(origins, ctx) do
    if is_list(ctx[:requester_source_message_ids]), do: [], else: origins
  end

  # A per-call context that carries no admitted source ids still carries the
  # transcript envelope it was built from. Only that envelope (messages and
  # the last ack) is admitted for the query; the rest of the context is host
  # data and never becomes session state.
  defp context_source_ids(ctx) do
    SalixAgent.ToolCallProvenance.current_source_ids(%{
      messages: List.wrap(ctx[:messages] || ctx["messages"]),
      last_ack_message_id: ctx[:last_ack_message_id] || ctx["last_ack_message_id"] || 0
    })
  end

  defp dynamic_operation_entry(_provider, api) when not is_map(api), do: nil

  defp dynamic_operation_entry(provider, api) when is_map(api) do
    api_name = to_string(api["name"] || api[:name] || "")

    if api_name == "" do
      nil
    else
      op_id = operation_id(provider, api_name)
      summary = to_string(api["description"] || api[:description] || "")

      %{
        "name" => op_id,
        "summary" => summary,
        "manual" => operation_manual(provider, api_name, api),
        "input_schema" => operation_schema(api),
        "examples" => operation_help(provider, api_name, api)["examples"],
        "manual_available" => true,
        "helpable" => true,
        "callable" => true,
        "safety" => api["safety"] || api[:safety],
        "roles" => contract_list(api, "roles")
      }
      |> put_required_scopes(api)
    end
  end

  # ---- list_im_connects ----

  @doc false
  def list_im_connects(args, ctx) do
    mod = seam!()
    provider = args |> arg("provider") |> String.trim()

    case discovery_connects(mod, ctx) do
      {:ok, connects} when is_list(connects) ->
        connects =
          if provider == "" do
            connects
          else
            Enum.filter(connects, &(connect_provider(&1) == provider))
          end

        connects = Enum.filter(connects, &connect_visible_by_plugin?(ctx, &1))

        Jason.encode!(%{"connects" => connects})

      {:error, reason} ->
        raise error_message(reason)
    end
  end

  defp connect_provider(connect) when is_map(connect),
    do: to_string(connect["provider"] || connect[:provider] || "")

  defp connect_provider(_), do: ""

  defp connect_visible_by_plugin?(ctx, connect) do
    SalixAgent.PluginPolicy.visible_im_provider?(ctx, connect_provider(connect))
  end

  # ---- im.provider_apis_list ----

  @doc false
  def builtin_help?(name), do: not is_nil(builtin_help_entry(name))

  @doc false
  def builtin_help_entry(name), do: builtin_help_entry(name, %{})

  @doc false
  def builtin_help_entry("im_api." <> rest, ctx) when is_map(ctx) do
    mod = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)

    with true <- builtin_manual_supported?(mod),
         [provider, api] <- String.split(rest, ".", parts: 2),
         true <-
           provider != "" and provider == String.trim(provider) and api != "" and
             api == String.trim(api),
         {:ok, %{"apis" => apis}, role_filter} when is_list(apis) <-
           builtin_manual_for_provider(mod, provider, ctx),
         %{} = contract <-
           Enum.find(
             apis,
             &(String.replace_prefix(operation_name(&1), provider <> ".", "") == api)
           ) do
      if internal_entry_allowed?(contract, ctx, role_filter) do
        dynamic_operation_entry(provider, contract)
      else
        nil
      end
    else
      _ -> nil
    end
  end

  def builtin_help_entry(_name, _ctx), do: nil

  defp builtin_manual_supported?(mod) do
    is_atom(mod) and not is_nil(mod) and SystemsRuntime.Proc.ensure_loaded?(mod) and
      (function_exported?(mod, :builtin_provider_manual, 1) or
         function_exported?(mod, :builtin_provider_manual, 2))
  end

  defp builtin_manual_for_provider(mod, "internal", ctx),
    do: trusted_internal_builtin_manual(mod, ctx)

  defp builtin_manual_for_provider(_mod, provider, _ctx) do
    with {:ok, manual} <- builtin_manual(provider), do: {:ok, manual, nil}
  end

  defp trusted_internal_builtin_manual(mod, ctx) do
    with agent_id when agent_id != "" <- ctx_agent_id(ctx),
         {:ok, %{"apis" => apis} = manual} when is_list(apis) <-
           discovery_manual(mod, "internal", ctx) do
      agent_scoped? =
        (SystemsRuntime.Proc.ensure_loaded?(mod) and function_exported?(mod, :provider_manual, 3)) or
          function_exported?(mod, :provider_manual, 2)

      role_filter = explicit_ctx_role(ctx) || if(agent_scoped?, do: :already_scoped, else: nil)
      {:ok, manual, role_filter}
    else
      _ ->
        case explicit_ctx_role(ctx) do
          role when role in ["router", "worker"] ->
            manual_res =
              if function_exported?(mod, :builtin_provider_manual, 2) do
                mod.builtin_provider_manual("internal", %{
                  role: role,
                  purpose: explicit_ctx_purpose(ctx)
                })
              else
                builtin_manual("internal")
              end

            with {:ok, manual} <- manual_res, do: {:ok, manual, role}

          _ ->
            with {:ok, manual} <- builtin_manual("internal"), do: {:ok, manual, nil}
        end
    end
  end

  defp internal_entry_allowed?(contract, ctx, :already_scoped) when is_map(contract),
    do: runtime_allowed?(contract, ctx_runtime_kind(ctx))

  defp internal_entry_allowed?(contract, ctx, role_filter)
       when is_map(contract) and is_binary(role_filter),
       do:
         role_allowed?(contract, role_filter) and
           runtime_allowed?(contract, ctx_runtime_kind(ctx))

  defp internal_entry_allowed?(contract, _ctx, nil) when is_map(contract), do: true
  defp internal_entry_allowed?(_contract, _ctx, _role_filter), do: false

  defp internal_summary_role(apis, :already_scoped) do
    has_router_only? =
      Enum.any?(apis, fn api ->
        roles = contract_list(api, "roles")
        roles != [] and "router" in roles and "worker" not in roles
      end)

    has_worker_only? =
      Enum.any?(apis, fn api ->
        roles = contract_list(api, "roles")
        roles != [] and "worker" in roles and "router" not in roles
      end)

    if has_router_only? and not has_worker_only?, do: "router", else: ""
  end

  defp internal_summary_role(_apis, role_filter) when is_binary(role_filter), do: role_filter
  defp internal_summary_role(_apis, _role_filter), do: ""

  defp explicit_ctx_role(ctx) when is_map(ctx) do
    case Map.get(ctx, :role) || Map.get(ctx, "role") do
      role when role in [nil, ""] -> nil
      role -> to_string(role)
    end
  end

  defp explicit_ctx_role(_ctx), do: nil

  defp explicit_ctx_purpose(ctx) when is_map(ctx) do
    case Map.get(ctx, :purpose) || Map.get(ctx, "purpose") do
      purpose when is_binary(purpose) and purpose != "" ->
        purpose

      purpose when is_atom(purpose) and not is_nil(purpose) ->
        Atom.to_string(purpose)

      _ ->
        case Map.get(ctx, :collaboration_policy) || Map.get(ctx, "collaboration_policy") do
          policy when policy in [:restricted, "restricted"] ->
            "collaboration_worker"

          policy when policy in [:team_restricted, "team_restricted"] ->
            "team_collaboration_worker"

          _ ->
            nil
        end
    end
  end

  defp builtin_manual(provider) do
    mod = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)

    cond do
      not (is_atom(mod) and not is_nil(mod) and SystemsRuntime.Proc.ensure_loaded?(mod)) ->
        {:error, :unsupported}

      function_exported?(mod, :builtin_provider_manual, 1) ->
        mod.builtin_provider_manual(provider)

      function_exported?(mod, :builtin_provider_manual, 2) ->
        mod.builtin_provider_manual(provider, %{})

      true ->
        {:error, :unsupported}
    end
  end

  @doc false
  def provider_apis_list(%{"provider" => raw_provider} = args, ctx)
      when is_binary(raw_provider) and map_size(args) == 1 do
    case String.trim(raw_provider) do
      "" ->
        connected_provider_apis_list(args, ctx)

      "internal" ->
        mod = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)

        if builtin_manual_supported?(mod) do
          case trusted_internal_builtin_manual(mod, ctx) do
            {:ok, %{"apis" => apis}, role_filter} when is_list(apis) ->
              summary_role = internal_summary_role(apis, role_filter)

              entries =
                apis
                |> Enum.filter(&internal_entry_allowed?(&1, ctx, role_filter))
                |> Enum.map(fn api ->
                  provider_api_summary("internal", api, nil, summary_role)
                  |> Map.delete("callable")
                end)

              Jason.encode!(%{"provider" => "internal", "apis" => entries})

            _ ->
              connected_provider_apis_list(args, ctx)
          end
        else
          connected_provider_apis_list(args, ctx)
        end

      provider ->
        case builtin_manual(provider) do
          {:ok, %{"apis" => apis}} when is_list(apis) ->
            # This path never resolves connections, permissions or tenant plugins.
            entries =
              Enum.map(apis, fn api ->
                provider_api_summary(provider, api, nil, "") |> Map.delete("callable")
              end)

            Jason.encode!(%{"provider" => provider, "apis" => entries})

          _ ->
            connected_provider_apis_list(args, ctx)
        end
    end
  end

  def provider_apis_list(args, ctx), do: connected_provider_apis_list(args, ctx)

  defp connected_provider_apis_list(args, ctx) do
    provider = args |> arg("provider") |> String.trim()
    connect_id = args |> arg("connect_id") |> String.trim()
    mod = seam!()

    with {:ok, resolved_provider, connect} <-
           resolve_provider_connect(mod, ctx, provider, connect_id) do
      case discovery_manual(mod, resolved_provider, ctx) do
        {:ok, %{"apis" => apis}} when is_list(apis) ->
          Jason.encode!(%{
            "provider" => resolved_provider,
            "connect_id" => if(connect_id == "", do: nil, else: connect_id),
            "apis" =>
              apis
              |> Enum.filter(&operation_allowed?(&1, ctx))
              |> Enum.map(&provider_api_summary(resolved_provider, &1, connect, ctx_role(ctx)))
          })

        {:ok, _manual} ->
          Jason.encode!(%{
            "provider" => resolved_provider,
            "connect_id" => connect_id,
            "apis" => []
          })

        {:error, :unsupported} ->
          raise "unsupported provider"

        {:error, reason} ->
          raise error_message(reason)
      end
    end
  end

  defp resolve_provider_connect(_mod, _ctx, "", ""),
    do: raise("provider or connect_id is required")

  defp resolve_provider_connect(mod, ctx, "", connect_id) when connect_id != "" do
    case discovery_connects(mod, ctx) do
      {:ok, connects} when is_list(connects) ->
        case Enum.find(
               connects,
               &(connect_id(&1) == connect_id and connect_visible_by_plugin?(ctx, &1) and
                   SalixAgent.PluginPolicy.visible_im_provider?(ctx, connect_provider(&1)))
             ) do
          nil ->
            raise "connect not found"

          connect ->
            inferred = connect_provider(connect)

            if inferred != "",
              do: {:ok, inferred, connect},
              else: raise("provider is not visible to this session")
        end

      {:error, reason} ->
        raise error_message(reason)
    end
  end

  defp resolve_provider_connect(mod, ctx, provider, connect_id) do
    case discovery_connects(mod, ctx) do
      {:ok, connects} when is_list(connects) ->
        provider_visible? =
          (Enum.any?(connects, &(connect_provider(&1) == provider)) or
             provider in group_providers(mod, ctx_agent_id(ctx), ctx)) and
            SalixAgent.PluginPolicy.visible_im_provider?(ctx, provider)

        cond do
          not provider_visible? ->
            raise "provider is not visible to this session"

          connect_id == "" ->
            {:ok, provider, nil}

          true ->
            case Enum.find(
                   connects,
                   &(connect_provider(&1) == provider and connect_id(&1) == connect_id and
                       connect_visible_by_plugin?(ctx, &1))
                 ) do
              nil -> raise "connect not found"
              connect -> {:ok, provider, connect}
            end
        end

      {:error, reason} ->
        raise error_message(reason)
    end
  end

  defp provider_api_summary(provider, api, connect, role) when is_map(api) do
    name = to_string(api["name"] || api[:name] || "")

    %{
      "operation_id" =>
        "im_api." <> provider <> "." <> String.replace_prefix(name, provider <> ".", ""),
      "api" => name,
      "summary" => to_string(api["description"] || api[:description] || ""),
      "manual_available" => true,
      "helpable" => true,
      "callable" => true
    }
    |> put_scope_availability(api, connect)
    |> put_router_only(api, role)
  end

  # The Router sees its own operations here; a Worker it delegates to does not.
  defp put_router_only(summary, api, "router") do
    roles = contract_list(api, "roles")

    if roles != [] and "worker" not in roles,
      do: Map.put(summary, "router_only", true),
      else: summary
  end

  defp put_router_only(summary, _api, _role), do: summary

  defp require_visible_connect(mod, ctx, provider, connect_id_arg) do
    case visible_connect(mod, ctx, provider, connect_id_arg) do
      {:ok, _connect} -> :ok
      {:error, reason} -> raise error_message(reason)
    end
  end

  defp visible_connect(mod, ctx, provider, connect_id_arg) do
    case discovery_connects(mod, ctx) do
      {:ok, connects} when is_list(connects) ->
        case Enum.find(
               connects,
               &(connect_provider(&1) == provider and connect_id(&1) == connect_id_arg and
                   connect_visible_by_plugin?(ctx, &1))
             ) do
          nil -> {:error, "connect not found"}
          connect -> {:ok, connect}
        end

      {:error, reason} ->
        {:error, error_message(reason)}
    end
  end

  defp connect_id(connect) when is_map(connect),
    do: to_string(connect["connect_id"] || connect[:connect_id] || "")

  defp connect_id(_), do: ""

  @doc false
  def sole_visible_read_connect_id("im_api." <> rest, ctx) when is_map(ctx) do
    mod = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)

    with true <-
           is_atom(mod) and not is_nil(mod) and SystemsRuntime.Proc.ensure_loaded?(mod) and
             function_exported?(mod, :provider_manual, 1),
         {:ok, provider, api} <- parse_operation(rest),
         {:ok, %{"apis" => apis}} when is_list(apis) <- mod.provider_manual(provider),
         %{} = contract <- Enum.find(apis, &(operation_name(&1) == api)),
         true <- connect_required?(contract),
         "read" <- to_string(contract["safety"] || contract[:safety] || ""),
         true <- operation_allowed?(contract, ctx),
         {:ok, connects} when is_list(connects) <- discovery_connects(mod, ctx),
         [sole] <-
           Enum.filter(
             connects,
             &(connect_provider(&1) == provider and connect_visible_by_plugin?(ctx, &1) and
                 String.trim(connect_id(&1)) != "")
           ) do
      {:ok, connect_id(sole)}
    else
      _ -> :none
    end
  end

  def sole_visible_read_connect_id(_target, _ctx), do: :none

  @doc false
  def call_dynamic_operation("im_api." <> rest = operation_id, args, ctx) when is_map(args) do
    args = SalixAgent.Tools.normalize_tool_params(operation_id, args, ctx)

    case parse_operation(rest) do
      {:ok, provider, api} ->
        mod = seam!()
        connect_id = args |> arg("connect_id") |> String.trim()
        params = drop_param(args, "connect_id")

        with :ok <- require_operation_connect(mod, ctx, provider, api, connect_id),
             :ok <- require_operation_allowed(mod, provider, api, ctx) do
          maybe_emit_messaging_activity(ctx, provider, api)
          call_seam(mod, ctx, provider, connect_id, api, params)
        end

      {:error, reason} ->
        raise reason
    end
  end

  defp parse_operation(rest) do
    case String.split(rest, ".", parts: 2) do
      [provider, api] when provider != "" and api != "" ->
        {:ok, provider, provider <> "." <> api}

      _ ->
        {:error, "invalid IM operation id"}
    end
  end

  # This runs only after Tools validated disclosure/schema and this adapter
  # confirmed the target connect. It intentionally carries no model-authored
  # arguments.
  defp maybe_emit_messaging_activity(ctx, "internal", "internal.send_message") do
    case {ctx_agent_id(ctx), ctx_session_id(ctx)} do
      {agent_id, session_id} when agent_id != "" and session_id != "" ->
        SalixAgent.ActivityEvent.typing(agent_id, session_id)

      _missing_runtime_identity ->
        :ok
    end
  end

  defp maybe_emit_messaging_activity(_ctx, _provider, _api), do: :ok

  defp ctx_session_id(ctx) when is_map(ctx) do
    (Map.get(ctx, :session_id) || Map.get(ctx, "session_id") || "")
    |> present_string()
  end

  defp ctx_session_id(_ctx), do: ""

  defp operation_help(provider, api, contract) do
    op_id = "im_api." <> provider <> "." <> String.replace_prefix(api, provider <> ".", "")

    %{
      "name" => op_id,
      "summary" => to_string(contract["description"] || contract[:description] || ""),
      "manual" => operation_manual(provider, api, contract),
      "input_schema" => operation_schema(contract),
      "examples" => %{
        "internal_llm" => %{
          "tool" => "call",
          "arguments" => %{
            "tool" => op_id,
            "params" => example_params(contract)
          }
        },
        "script" => %{
          "call" =>
            "sf_host_call(\"salix.call\", " <>
              Jason.encode!(%{"tool" => op_id, "args" => example_params(contract)}) <>
              ", 20000)"
        }
      }
    }
  end

  defp operation_schema(contract) do
    case contract["input_schema"] || contract[:input_schema] do
      %{} = schema -> add_connect_id_to_schema(schema, connect_required?(contract))
      _missing -> legacy_operation_schema(contract)
    end
  end

  defp legacy_operation_schema(contract) do
    params = contract["parameters"] || contract[:parameters] || %{}

    properties =
      params
      |> Enum.map(fn {key, desc} -> {to_string(key), parameter_schema(desc)} end)
      |> Map.new()
      |> Map.put_new("connect_id", %{
        "type" => "string",
        "description" => "connect_id from source context, user instruction, or discovery"
      })

    %{
      "type" => "object",
      "properties" => properties,
      "required" => required_params(contract)
    }
  end

  defp add_connect_id_to_schema(schema, connect_required?) do
    schema = stringify_schema_keys(schema)

    properties =
      schema
      |> Map.get("properties", %{})
      |> Map.put_new("connect_id", %{
        "type" => "string",
        "description" => "connect_id from source context, user instruction, or discovery"
      })

    required =
      schema
      |> Map.get("required", [])
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> then(&Enum.uniq(if(connect_required?, do: ["connect_id" | &1], else: &1)))

    schema
    |> Map.put_new("type", "object")
    |> Map.put("properties", properties)
    |> Map.put("required", required)
  end

  defp stringify_schema_keys(value) when is_map(value) do
    Map.new(value, fn {key, nested} -> {to_string(key), stringify_schema_keys(nested)} end)
  end

  defp stringify_schema_keys(value) when is_list(value),
    do: Enum.map(value, &stringify_schema_keys/1)

  defp stringify_schema_keys(value), do: value

  defp operation_manual(provider, api, contract) do
    required = required_params(contract)
    required_scopes = contract_list(contract, "required_scopes")
    description = to_string(contract["description"] || contract[:description] || "")

    required_line =
      if required == [],
        do: "see query/cursor alternatives in input_schema",
        else: Enum.join(required, ", ")

    [
      description,
      "Provider: #{provider}",
      "API: #{api}",
      "Required params: " <> required_line,
      required_scopes_line(required_scopes),
      case contract["task_payload_params"] do
        fields when is_list(fields) ->
          "Delegatable through internal.task.create execution_requests. Worker payload params: " <>
            Enum.join(fields, ", ") <>
            ". All other params must match the granted values, including absence."

        _ ->
          ""
      end,
      if(connect_required?(contract),
        do:
          "Use connect_id from source context, user instruction, or im.connects_list discovery.",
        else:
          "Omit connect_id for the group's connected data domains; an explicit connect_id only narrows the search."
      ),
      scope_evidence_hint(required_scopes),
      operation_provider_hint(provider, api)
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp operation_provider_hint("slack", "slack.send_dm") do
    "For Slack DMs to a named or handle target without a user_id, resolve the target with slack.list_users using a query, then put the returned id into user_id and the person's name or email into recipient. Ask for clarification if there is no clear single match."
  end

  defp operation_provider_hint("slack", _api) do
    "For Slack replies, put channel_id from the current IM provider message context into channel and put thread_ts into thread_ts when replying in a thread. For Slack DMs to a named person without user_id, resolve user_id with slack.list_users query."
  end

  defp operation_provider_hint(_provider, _api), do: ""

  defp required_scopes_line([]), do: ""
  defp required_scopes_line(scopes), do: "Required provider scopes: " <> Enum.join(scopes, ", ")

  defp scope_evidence_hint([]), do: ""

  defp scope_evidence_hint(_scopes) do
    "In im.provider_apis_list, callable=true means Comma can dispatch the operation; scope_availability is connect-specific OAuth evidence. unknown is not proof of denial, and the current provider API result remains authoritative."
  end

  defp put_required_scopes(entry, contract) do
    case contract_list(contract, "required_scopes") do
      [] -> entry
      scopes -> Map.put(entry, "required_scopes", scopes)
    end
  end

  defp put_scope_availability(entry, contract, connect) do
    required_scopes = contract_list(contract, "required_scopes")

    if required_scopes == [] do
      entry
    else
      {availability, missing_scopes} = scope_availability(connect, required_scopes)

      entry
      |> Map.put("required_scopes", required_scopes)
      |> Map.put("scope_availability", availability)
      |> maybe_put_missing_scopes(missing_scopes)
    end
  end

  defp scope_availability(nil, _required_scopes), do: {"unknown", []}

  defp scope_availability(connect, required_scopes) when is_map(connect) do
    case connect["oauth_bot_scopes"] || connect[:oauth_bot_scopes] do
      %{"status" => "known", "scopes" => scopes} ->
        scope_availability_from_snapshot(scopes, required_scopes)

      %{status: "known", scopes: scopes} ->
        scope_availability_from_snapshot(scopes, required_scopes)

      _unknown ->
        {"unknown", []}
    end
  end

  defp scope_availability(_connect, _required_scopes), do: {"unknown", []}

  defp scope_availability_from_snapshot(scopes, required_scopes)
       when is_list(scopes) and is_list(required_scopes) do
    if Enum.all?(scopes, &(is_binary(&1) and String.trim(&1) != "")) do
      granted = MapSet.new(scopes)
      missing = Enum.reject(required_scopes, &MapSet.member?(granted, &1))
      if missing == [], do: {"granted", []}, else: {"missing", missing}
    else
      {"unknown", []}
    end
  end

  defp scope_availability_from_snapshot(_scopes, _required_scopes), do: {"unknown", []}

  defp maybe_put_missing_scopes(entry, []), do: entry
  defp maybe_put_missing_scopes(entry, scopes), do: Map.put(entry, "missing_scopes", scopes)

  defp parameter_schema(%{} = spec) do
    %{"description" => parameter_description(spec)}
    |> put_optional_type(spec["type"] || spec[:type])
    |> put_optional_schema("items", spec["items"] || spec[:items])
    |> put_optional_enum(spec["enum"] || spec[:enum])
  end

  defp parameter_schema(desc), do: %{"description" => to_string(desc)}

  defp parameter_description(spec) do
    to_string(
      spec["description"] || spec[:description] || spec["summary"] || spec[:summary] || ""
    )
  end

  defp put_optional_type(schema, nil), do: schema
  defp put_optional_type(schema, type), do: Map.put(schema, "type", to_string(type))

  defp put_optional_schema(schema, key, value) when is_map(value), do: Map.put(schema, key, value)
  defp put_optional_schema(schema, _key, _value), do: schema

  defp put_optional_enum(schema, enum) when is_list(enum), do: Map.put(schema, "enum", enum)
  defp put_optional_enum(schema, _enum), do: schema

  defp example_params(contract) do
    case call_example_params(contract) do
      %{} = params ->
        params

      nil ->
        params = contract["parameters"] || contract[:parameters] || %{}

        contract
        |> contract_required_params()
        |> Map.new(&{&1, parameter_example(parameter_spec(params, &1), &1)})
        |> Map.put_new(
          "connect_id",
          "connect_id from source context, user instruction, or discovery"
        )
    end
  end

  defp call_example_params(contract) when is_map(contract) do
    case get_in(contract, ["call", "arguments", "params"]) do
      params when is_map(params) -> params
      _ -> nil
    end
  end

  defp parameter_spec(params, name) when is_map(params) do
    Enum.find_value(params, fn {key, value} ->
      if to_string(key) == name, do: value
    end)
  end

  defp parameter_spec(_params, _name), do: nil

  defp parameter_example(%{} = spec, name) do
    cond do
      Map.has_key?(spec, "example") -> spec["example"]
      Map.has_key?(spec, :example) -> spec[:example]
      to_string(spec["type"] || spec[:type] || "") == "array" -> []
      to_string(spec["type"] || spec[:type] || "") == "object" -> %{}
      to_string(spec["type"] || spec[:type] || "") == "integer" -> 1
      to_string(spec["type"] || spec[:type] || "") == "number" -> 1
      to_string(spec["type"] || spec[:type] || "") == "boolean" -> true
      true -> "required " <> name
    end
  end

  defp parameter_example(_spec, name), do: "required " <> name

  defp drop_param(args, key) do
    args
    |> Map.delete(key)
    |> Map.delete(String.to_atom(key))
  end

  @doc """
  A Message the server writes for the Agent, sent through the same internal
  send seam as the Agent's own (delivery, egress archive): `binding` is tool
  context that only server code sets, such as the computer and runtime of a
  local-account question card (`SalixAgent.Tools.DeviceConnection`).
  """
  def server_send(ctx, params, binding) when is_map(params) and is_map(binding) do
    case SystemsRuntime.get_env(:salix_agent, :im_provider_mod) do
      nil ->
        {:error, :im_unavailable}

      mod ->
        ctx = Map.merge(ctx, binding)
        call_seam(mod, ctx, "internal", "internal", "internal.send_message", params)
    end
  end

  defp call_seam(mod, ctx, provider, connect_id, api, params) do
    broker = maybe_start_egress_archive_broker(ctx, provider, api)

    args =
      %{"connect_id" => connect_id, "params" => params}
      |> put_present("tool_call_id", ctx[:tool_call_id])
      |> Map.put(
        "tool_context",
        provider_tool_context(ctx)
        |> maybe_put_own_work(provider, api, params)
        |> put_task_text_provider_context(provider, api, ctx[:task_text_input])
        |> maybe_put_egress_archive_broker(broker)
      )

    try do
      case mod.call_api(ctx_agent_id(ctx), provider, api, args) do
        {:ok, result} when is_binary(result) ->
          with_egress(result, ctx, provider, connect_id, api, params, nil)

        {:ok, %{} = result} ->
          {reservation, result} = Map.pop(result, @egress_archive_reservation_key)
          {resolved_task_content, result} = Map.pop(result, :resolved_task_content)

          archive_params =
            if is_list(resolved_task_content),
              do: Map.put(params, "content", resolved_task_content),
              else: params

          maybe_archive_committed_egress(
            ctx,
            provider,
            api,
            connect_id,
            archive_params,
            result,
            reservation
          )

          result =
            if provider == "internal" and api == "internal.task.create",
              do: SalixAgent.Tools.TaskCard.after_create(result, ctx, params),
              else: result

          result
          |> encode_provider_result()
          |> with_egress(ctx, provider, connect_id, api, params, result)

        {:ok, result} ->
          result
          |> encode_provider_result()
          |> with_egress(ctx, provider, connect_id, api, params, nil)

        {:error, %{} = failure} ->
          provider_failure(failure)

        {:error, "unknown_delivery_outcome_do_not_retry:" <> _ = reason} ->
          provider_failure(%{
            "error_class" => "unknown_delivery_outcome_do_not_retry",
            "public_summary" => reason,
            "message" => reason
          })

        {:error, reason} ->
          raise error_message(reason)
      end
    after
      SalixAgent.EventArchive.EgressReservationBroker.stop(broker)
    end
  end

  require SalixAgent.InternalSession

  @doc false
  def put_task_text_input(
        %{
          name: "im_api.internal.send_message",
          args: %{"task_message_text" => %{"message_id" => id}}
        },
        activation,
        call_ctx,
        session
      )
      when SalixAgent.InternalSession.is_session(session) do
    group_id = activation[:group_id]
    sources = List.wrap(activation[:source_message_ids])
    passive = List.wrap(activation[:passive_source_message_ids])

    origin =
      Enum.find(List.wrap(activation[:trusted_origins]), fn
        %{
          "provider" => "internal",
          "agent_group_id" => ^group_id,
          "conversation_kind" => "agent_task",
          "source_actor_type" => "agent",
          "message_id" => ^id,
          "source_message_id" => source
        } ->
          source in sources and source not in passive

        _ ->
          false
      end)

    with %{"source_message_id" => source} <- origin,
         text when is_binary(text) <-
           SalixAgent.InternalSession.query(session, :provider_request_input_text, source) do
      Map.put(call_ctx, :task_text_input, %{"origin" => origin, "text" => text})
    else
      _ -> call_ctx
    end
  end

  def put_task_text_input(_call, _activation, call_ctx, _session), do: call_ctx

  defp put_task_text_provider_context(context, "internal", "internal.send_message", %{} = input),
    do: Map.put(context, "task_text_input", input)

  defp put_task_text_provider_context(context, _provider, _api, _input), do: context

  # The provider confirmed the send: its egress fact (where it went, the call
  # that sent it) rides with the result, so the ledger settles by where a
  # message went whichever path sent it, a script's nested call included, and
  # an async send at its completion.
  defp with_egress(content, ctx, provider, connect_id, api, params, result) do
    session_id =
      case Map.get(ctx, :session_id, Map.get(ctx, "session_id")) do
        id when is_binary(id) -> id
        _none -> nil
      end

    event =
      SalixAgent.InternalSession.provider_egress_event(
        session_id,
        operation_id(provider, api),
        Map.put(params, "connect_id", connect_id),
        result,
        # The transcript call the send belongs to: a `script.run` host call
        # answers for the outer call, whose round the transcript holds.
        ctx[:transcript_call_id] || ctx[:tool_call_id],
        # That call's round, known to the host after compaction too.
        if(is_integer(ctx[:assistant_message_id]), do: ctx[:assistant_message_id])
      )

    if is_map(event), do: {content, [event]}, else: content
  end

  # A Task the Router creates for its own duty or initiative (`own_work`) is
  # nobody's request, so the person still in the activation is not its source:
  # it takes neither their thread as its reply source nor a card there.
  defp maybe_put_own_work(tool_context, "internal", "internal.task.create", params) do
    if SalixAgent.Tools.TaskCard.own_work?(params),
      do: Map.put(tool_context, "person_source_superseded", true),
      else: tool_context
  end

  defp maybe_put_own_work(tool_context, _provider, _api, _params), do: tool_context

  defp maybe_start_egress_archive_broker(ctx, "internal", "internal.send_message") do
    SalixAgent.EventArchive.EgressReservationBroker.start(ctx, ctx_session_id(ctx))
  end

  defp maybe_start_egress_archive_broker(_ctx, _provider, _api), do: nil

  defp maybe_put_egress_archive_broker(tool_context, nil), do: tool_context

  defp maybe_put_egress_archive_broker(tool_context, broker),
    do: Map.put(tool_context, @egress_archive_broker_key, broker)

  # `internal.send_message` is the explicit user-visible commit boundary. The
  # Conversation owner asks the broker to reserve exactly when an uncommitted
  # idempotency identity is about to append. A committed retry therefore makes
  # neither another reservation nor another egress item.
  defp maybe_archive_committed_egress(
         ctx,
         "internal",
         "internal.send_message",
         connect_id,
         params,
         %{} = result,
         reservation
       ) do
    if map_value(result, "inserted") == true do
      SalixAgent.EventArchive.Emit.egress(
        ctx,
        ctx_session_id(ctx),
        %{
          "method" => "im_api.internal.send_message",
          "connect_id" => connect_id,
          "params" => Map.put(params, "connect_id", connect_id),
          "result" => result
        },
        reservation
      )
    end

    :ok
  end

  defp maybe_archive_committed_egress(
         _ctx,
         _provider,
         _api,
         _connect_id,
         _params,
         _result,
         _reservation
       ),
       do: :ok

  defp provider_failure(failure) do
    public_summary =
      failure
      |> map_value("public_summary")
      |> bounded_public_summary()

    if public_summary do
      diagnostic = failure_diagnostic(failure)

      error_class =
        failure
        |> map_value("error_class")
        |> to_string()
        |> String.trim()
        |> case do
          "" -> "provider_error"
          value -> String.slice(value, 0, 128)
        end

      {:tool_failure, diagnostic, error_class, "user_reportable", public_summary, []}
    else
      # A stable code becomes the error class. A map without a code keeps
      # the generic tool error class.
      case failure_code(failure) do
        nil ->
          raise error_message(failure)

        code ->
          diagnostic =
            case Jason.encode(failure) do
              {:ok, encoded} -> encoded
              {:error, _reason} -> inspect(failure)
            end

          {:tool_failure, diagnostic, code, "model_only", nil, []}
      end
    end
  end

  defp failure_code(failure) do
    ["error_class", "code"]
    |> Enum.map(&map_value(failure, &1))
    |> Enum.find_value(fn
      value when is_binary(value) ->
        if Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, value), do: value

      _other ->
        nil
    end)
  end

  defp failure_diagnostic(failure) do
    case map_value(failure, "message") do
      message when is_binary(message) and message != "" -> message
      _missing -> inspect(failure)
    end
  end

  defp bounded_public_summary(summary) when is_binary(summary) do
    case String.trim(summary) do
      "" -> nil
      value -> String.slice(value, 0, 512)
    end
  end

  defp bounded_public_summary(_summary), do: nil

  defp map_value(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, String.to_atom(key))

  # Historical fetch operations stage bytes into VFS. Return a provider-neutral
  # file block as well as the ordinary JSON result so a synchronous image
  # result's following model request can carry native image input, and so any
  # other attachment is announced with the workspace path the agent reads with
  # its own tools. Async results preserve this exact block array in the durable
  # result; after an unpaged tool_call.get_result, ImageRefs recovers it for the
  # subsequent request.
  defp encode_provider_result(%{"vfs_path" => path} = result) when is_binary(path) do
    mime = to_string(result["mime_type"] || result["mimetype"] || "")
    filename = to_string(result["file_name"] || result["name"] || Path.basename(path))

    file_block =
      case native_image_mime(mime, filename || path) do
        {:ok, image_mime} ->
          %{
            "type" => "image",
            "file_ref" => %{"environment_id" => "vfs", "path" => path},
            "file_name" => filename,
            "mime_type" => image_mime,
            "size" => result["size"]
          }

        :error ->
          %{
            "type" => "file",
            "path" => path,
            "file_name" => filename,
            "title" => filename,
            "mime_type" => mime,
            "size" => result["size"]
          }
      end
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
      |> Map.new()

    Jason.encode!([
      %{"type" => "text", "text" => Jason.encode!(result)},
      file_block
    ])
  end

  defp encode_provider_result(result), do: Jason.encode!(result)

  # Provider downloads can legitimately omit Content-Type. Only infer a native
  # image for generic MIME values and a known image extension; explicit MIME
  # remains authoritative. This stays local because salix_agent must not depend
  # on the salix_im application at compile time.
  defp native_image_mime(mime, filename) do
    declared =
      mime
      |> to_string()
      |> String.split(";", parts: 2)
      |> List.first()
      |> String.trim()
      |> String.downcase()

    inferred =
      case filename |> to_string() |> Path.extname() |> String.downcase() do
        ".gif" -> "image/gif"
        ".jpeg" -> "image/jpeg"
        ".jpg" -> "image/jpeg"
        ".png" -> "image/png"
        ".webp" -> "image/webp"
        _ -> nil
      end

    cond do
      String.starts_with?(declared, "image/") -> {:ok, declared}
      declared in ["", "application/octet-stream"] and is_binary(inferred) -> {:ok, inferred}
      true -> :error
    end
  end

  defp operation_id(provider, api),
    do: "im_api." <> provider <> "." <> String.replace_prefix(api, provider <> ".", "")

  @doc false
  def provider_tool_context(ctx) when is_map(ctx) do
    activation_source_ids = correlated_source_message_ids(ctx)
    scoped_source_ids = scoped_source_message_ids(ctx)
    source_message_id = current_source_message_id(ctx, scoped_source_ids)
    trusted_origin = SalixStore.ActingPerson.origin(ctx)

    {source_message_ids, trusted_origins} =
      operation_provenance(ctx, source_message_id, scoped_source_ids, trusted_origin)

    %{
      "agent_id" => ctx[:agent_id] || ctx["agent_id"],
      "session_id" => ctx[:session_id] || ctx["session_id"],
      # Who the call acts for (`SalixStore.ActingPerson`), the only identity
      # the provider reads.
      "acting" => SalixStore.ActingPerson.encode(SalixStore.ActingPerson.get(ctx)),
      "source_message_ids" => source_message_ids,
      # Every source the activation holds, narrowed above for authorization:
      # its send in a held mention's thread answers that mention
      # (`SalixIM.MentionReplyLatency`).
      "activation_source_message_ids" => activation_source_ids,
      # Passive context that rode in with the input that woke the
      # activation, such as a finished meeting: it neither grants nor
      # restricts a provider call (`SalixIM.Provider.passive_source_ids/1`).
      "passive_source_message_ids" =>
        ctx[:passive_source_message_ids] || ctx["passive_source_message_ids"],
      "tenant_id" => ctx[:tenant_id] || ctx["tenant_id"],
      "group_id" => ctx[:group_id] || ctx["group_id"],
      "runtime_kind" => ctx[:runtime_kind] || ctx["runtime_kind"],
      "role" => ctx[:role] || ctx["role"],
      "trusted_origins" => trusted_origins,
      "triage_slack_read_source" => ctx[:triage_slack_read_source],
      "triage_scopes" => ctx[:triage_scopes],
      # The Task a station or Loop calls for (`SalixAgent.StationToolCalls`,
      # `SalixAgent.Loops.Capabilities`): a Worker's own Task creation names
      # it as the new Task's parent.
      "task_conversation_id" => ctx[:task_conversation_id] || ctx["task_conversation_id"],
      # Set only by `SalixAgent.Loops.Capabilities`: the call is a background
      # Loop's, even when the Loop has no creator to act for.
      "loop_id" => ctx[:loop_id],
      # A Task created now does not belong to the answered person who is still
      # the turn source (`SalixAgent.Tools.TaskCard.person_superseded?/1`).
      "person_source_superseded" => SalixAgent.Tools.TaskCard.person_superseded?(ctx) || nil,
      # Set only by server code (`server_send/3`), never from tool arguments.
      "local_account_binding" => ctx[:local_account_binding],
      # Set only by `SalixAgent.WorkerTaskFailureReport`: the message says the
      # Worker stopped without a result, and is no result.
      "worker_task_failure" => ctx[:worker_task_failure],
      "worker_task_failure_detail" => ctx[:worker_task_failure_detail],
      # Resolved once in trusted agent context so IM inline <UI> persistence
      # uses the exact same boolean (including explicit false) as draft streaming.
      "intelligent_ui_enabled" => SalixStore.IntelligentUI.enabled?(ctx)
    }
    |> put_target_widget_context(ctx)
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" or value == [] end)
    |> Map.new()
    |> put_reply_origin(ctx)
    |> Map.merge(SalixAgent.PolicyDecoder.extract_policies(ctx))
  end

  defp put_target_widget_context(context, ctx) do
    if not SalixAgent.Tools.TaskCard.person_superseded?(ctx) and
         SalixAgent.CollaborationPolicy.allowed_tool?(ctx, "home.widget.pin") and
         SalixAgent.HomeSpaces.allowed_tool?(ctx, "home.widget.pin") do
      context
      |> Map.put("target_widget_id", ctx[:target_widget_id] || ctx["target_widget_id"])
      |> Map.put("target_widget_ids", ctx[:target_widget_ids] || ctx["target_widget_ids"])
    else
      context
    end
  end

  # A call that bound the acting person apart (`requester_source_message_ids`)
  # names where a send without a destination goes separately, nil included:
  # `SalixIM.Provider.reply_origin/0` then never falls back to the person.
  defp put_reply_origin(context, ctx) do
    if Map.has_key?(ctx, :reply_origin),
      do: Map.put(context, "reply_origin", ctx[:reply_origin]),
      else: context
  end

  # Round's activation-wide IDs also correlate ACKs and tool completions.
  # IM authorization belongs to its current provider source instead: retaining
  # a no-wake meeting ID here makes unrelated Slack Tasks inherit that grant's
  # restrictions. Keep the full provenance only for internal/unbound calls.
  defp operation_provenance(ctx, current, source_ids, origin) do
    provider = if is_map(origin), do: origin[:provider] || origin["provider"]

    origin_source =
      if is_map(origin), do: origin[:source_message_id] || origin["source_message_id"]

    # A person bound apart from the reply sources narrows no reply source.
    if not is_list(ctx[:requester_source_message_ids]) and is_binary(provider) and
         provider not in ["", "internal"] and is_binary(current) and current in source_ids and
         origin_source == current do
      {[current], [origin]}
    else
      {source_ids, ctx[:trusted_origins] || ctx["trusted_origins"]}
    end
  end

  defp correlated_source_message_ids(ctx) do
    source_message_ids =
      case ctx[:activation_source_message_ids] || ctx[:source_message_ids] ||
             ctx["source_message_ids"] do
        message_ids when is_list(message_ids) and message_ids != [] -> message_ids
        _missing -> [SalixStore.ActingPerson.source_message_id(ctx)]
      end

    Enum.filter(source_message_ids, &(is_binary(&1) and &1 != ""))
  end

  # Authorization uses the call's narrowed `source_message_ids`, never the full
  # `activation_source_message_ids` retained for reply-latency correlation.
  defp scoped_source_message_ids(ctx) do
    source_message_ids =
      case ctx[:source_message_ids] || ctx["source_message_ids"] do
        message_ids when is_list(message_ids) and message_ids != [] -> message_ids
        _missing -> [SalixStore.ActingPerson.source_message_id(ctx)]
      end

    Enum.filter(source_message_ids, &(is_binary(&1) and &1 != ""))
  end

  defp current_source_message_id(ctx, source_message_ids) do
    current = SalixStore.ActingPerson.source_message_id(ctx)

    if is_binary(current) and current in source_message_ids,
      do: current,
      else: List.last(source_message_ids)
  end

  defp contract_required_params(contract) when is_map(contract) do
    contract
    |> Map.get("required_params", Map.get(contract, :required_params, []))
    |> case do
      params when is_list(params) -> Enum.map(params, &to_string/1)
      _ -> []
    end
  end

  defp connect_required?(contract),
    do: Map.get(contract, "connect_required", Map.get(contract, :connect_required, true)) != false

  defp required_params(contract),
    do:
      if(connect_required?(contract),
        do: ["connect_id" | contract_required_params(contract)],
        else: contract_required_params(contract)
      )

  defp require_operation_connect(mod, ctx, provider, api, connect_id) do
    group_operation? =
      case mod.provider_manual(provider) do
        {:ok, %{"apis" => apis}} ->
          Enum.any?(apis, &(operation_name(&1) == api and not connect_required?(&1)))

        _ ->
          false
      end

    if group_operation? do
      if SalixAgent.PluginPolicy.visible_im_provider?(ctx, provider),
        do: :ok,
        else: raise("provider is not visible to this session")
    else
      require_visible_connect(mod, ctx, provider, connect_id)
    end
  end

  defp require_operation_allowed(mod, provider, api, ctx) do
    case mod.provider_manual(provider) do
      {:ok, %{"apis" => apis}} when is_list(apis) ->
        case Enum.find(apis, &(operation_name(&1) == api)) do
          nil ->
            raise "unsupported provider api"

          contract ->
            if(operation_allowed?(contract, ctx), do: :ok, else: restricted_operation!())
        end

      {:error, :unsupported} ->
        raise "unsupported provider"

      {:error, reason} ->
        raise error_message(reason)

      _invalid_manual ->
        raise "unsupported provider api"
    end
  end

  defp operation_allowed?(contract, ctx) when is_map(contract) do
    role_allowed?(contract, ctx_role(ctx)) and runtime_allowed?(contract, ctx_runtime_kind(ctx))
  end

  defp operation_allowed?(_contract, _ctx), do: false

  defp role_allowed?(contract, role) do
    case contract_list(contract, "roles") do
      [] -> true
      roles -> role in roles
    end
  end

  defp runtime_allowed?(contract, runtime_kind) do
    case contract_list(contract, "runtimes") do
      [] -> true
      runtimes -> Atom.to_string(runtime_kind) in runtimes
    end
  end

  defp contract_list(contract, key) do
    contract
    |> Map.get(key, Map.get(contract, String.to_atom(key), []))
    |> List.wrap()
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp operation_name(contract) when is_map(contract),
    do: to_string(contract["name"] || contract[:name] || "")

  defp operation_name(_contract), do: ""

  defp ctx_role(ctx) when is_map(ctx) do
    ctx
    |> Map.get(:role, Map.get(ctx, "role", "worker"))
    |> to_string()
  end

  defp ctx_role(_ctx), do: "worker"

  defp ctx_runtime_kind(ctx) when is_map(ctx) do
    case Map.get(ctx, :runtime_kind, Map.get(ctx, "runtime_kind", :internal)) do
      kind when kind in [:internal, :script] -> kind
      "script" -> :script
      _internal_or_unknown -> :internal
    end
  end

  defp ctx_runtime_kind(_ctx), do: :internal

  defp restricted_operation!,
    do: raise("operation is not available to this agent role or runtime")

  # ---- seam + helpers ----

  defp seam! do
    SystemsRuntime.get_env(:salix_agent, :im_provider_mod) ||
      raise "control db is required"
  end

  defp error_message(reason) when is_binary(reason), do: reason
  defp error_message(reason), do: inspect(reason)

  defp arg(args, key), do: to_string(args[key] || args[String.to_atom(key)] || "")

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, ""), do: map
  defp put_present(map, key, value), do: Map.put(map, key, to_string(value))
end
