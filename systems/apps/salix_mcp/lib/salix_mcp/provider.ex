defmodule SalixMCP.Provider do
  @moduledoc false

  @behaviour SalixAgent.Tools.MCP

  alias SalixMCP.{Credentials, ExternalAccess, Gateway, HostedServices, Store}

  # Targets of MCP servers in the Comma desktop app, reached through the device's
  # Connector (SalixMCP.Connection client_mcp).
  @client_target_prefix "client:"
  # Written only by a plugin's setup or an administrator, never by an Agent's
  # mcp_manager.
  @setup_owned ["owner_user_id", :owner_user_id, "external_access", :external_access]

  @impl true
  def snapshot(agent_id) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      case Store.list_group_bindings_with_status(scope.tenant_id, scope.group_id,
             include_disabled: true
           ) do
        {:ok, bindings} ->
          provider_bindings = Enum.map(bindings, &provider_binding_state/1)

          {:ok,
           %{
             status: :ok,
             provider_state: %{
               "revision" => provider_revision(provider_bindings),
               "bindings" => provider_bindings
             },
             entries: Enum.flat_map(bindings, &binding_tool_entries/1)
           }}

        {:partial, bindings, _errors} ->
          provider_bindings = Enum.map(bindings, &provider_binding_state/1)

          {:ok,
           %{
             status: :partial,
             provider_state: %{
               "revision" => provider_revision(provider_bindings),
               "bindings" => provider_bindings
             },
             entries: Enum.flat_map(bindings, &binding_tool_entries/1)
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def provider_state(agent_id) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      bindings =
        Store.list_group_bindings(scope.tenant_id, scope.group_id, include_disabled: true)
        |> Enum.map(&provider_binding_state/1)

      {:ok,
       %{
         "revision" => provider_revision(bindings),
         "bindings" => bindings
       }}
    end
  end

  @impl true
  def dynamic_disclosure_entries(agent_id) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      entries =
        Store.list_group_bindings(scope.tenant_id, scope.group_id, include_disabled: true)
        |> Enum.flat_map(&binding_tool_entries/1)

      {:ok, entries}
    end
  end

  @doc "Returns the fail-closed safety class for one exact dynamic MCP operation."
  def operation_safety(agent_id, operation_id) do
    with {:ok, entries} <- dynamic_disclosure_entries(agent_id),
         %{} = entry <- Enum.find(entries, &(&1["name"] == operation_id)) do
      {:ok, entry["safety"] || "write"}
    else
      nil -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  @impl true
  def list_definitions(agent_id) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      {:ok, Store.list_definitions(scope.tenant_id)}
    end
  end

  @impl true
  def create_definition(agent_id, attrs) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      attrs =
        attrs
        |> stringify()
        |> Map.put_new("created_by", agent_id)
        |> Map.put_new("tenant_id", scope.tenant_id)

      Store.create_definition(attrs)
    end
  end

  @impl true
  def list_bindings(agent_id) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      bindings =
        Store.list_group_bindings(scope.tenant_id, scope.group_id, include_disabled: true)
        |> Enum.map(&put_operation_ids/1)
        |> Enum.map(&agent_binding_projection/1)

      {:ok, bindings}
    end
  end

  @impl true
  def create_binding(agent_id, attrs) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id),
         :ok <- not_client_binding(attrs) do
      Gateway.create_binding(scope.tenant_id, scope.group_id, Map.drop(attrs, @setup_owned))
    end
  end

  @impl true
  def update_binding(agent_id, binding_id, attrs) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id),
         {:ok, current} <- Store.get_binding(scope.tenant_id, scope.group_id, binding_id),
         :ok <- not_client_binding(current),
         :ok <- not_client_binding(attrs) do
      Gateway.update_binding(
        scope.tenant_id,
        scope.group_id,
        binding_id,
        Map.drop(attrs, @setup_owned)
      )
    end
  end

  # A Comma desktop app's own MCPs (Mac apps, Blender) are connected only by their
  # plugin's install from that device (Salix.Control.PluginSetup.connect_device/5).
  defp not_client_binding(attrs) do
    mcp_id = attrs["mcp_id"] || attrs[:mcp_id]
    target_ref = to_string(attrs["target_ref"] || attrs[:target_ref] || "")

    if SalixMCP.Builtins.client_mcp_id?(mcp_id) or client_target?(target_ref),
      do:
        {:error,
         {:bad_request,
          "The Comma desktop app's own MCPs (Mac apps, Blender) connect from Comma > Plugins on the computer they run on, not through mcp_manager."}},
      else: :ok
  end

  defp client_target?(target_ref), do: String.starts_with?(target_ref, @client_target_prefix)

  @impl true
  def set_binding_enabled(agent_id, binding_id, enabled) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      Gateway.set_binding_enabled(scope.tenant_id, scope.group_id, binding_id, enabled)
    end
  end

  @impl true
  def refresh_binding(agent_id, binding_id) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      Gateway.refresh_binding(scope.tenant_id, scope.group_id, binding_id)
    end
  end

  @impl true
  def authorize_binding(agent_id, binding_id, params) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      Credentials.start_remote_authorization(
        scope.tenant_id,
        scope.group_id,
        binding_id,
        params || %{}
      )
    end
  end

  @slack_send_tools ~w(slack_send_message slack_schedule_message)

  @impl true
  def call_tool(agent_id, binding_alias, tool_alias, args, ctx) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id),
         {:ok, binding} <-
           Store.find_binding_by_alias(scope.tenant_id, scope.group_id, binding_alias),
         :ok <- requester_owns(binding, ctx),
         {:ok, tool_name} <- resolve_tool_name(binding, tool_alias),
         {:ok, external_headers} <- ExternalAccess.headers(binding, tool_name, ctx),
         :ok <- enforce_slack_mcp_policy(scope, binding, tool_name, agent_id, ctx) do
      opts = [
        agent_id: agent_id,
        session_id: ctx[:session_id] || ctx["session_id"],
        tool_call_id: ctx[:tool_call_id] || ctx["tool_call_id"]
      ]

      call = fn extra ->
        Gateway.call_tool(
          scope.tenant_id,
          scope.group_id,
          binding["binding_id"],
          tool_name,
          args,
          opts ++ extra
        )
      end

      cond do
        # An external chat's call goes with its signed origin, in a session of
        # its own.
        external_headers != nil ->
          with {:error, refused} when refused in [:requester_unauthorized, :requester_forbidden] <-
                 call.(auth_headers: external_headers),
               do: {:error, "the MCP server refused this external chat"}

        HostedServices.per_requester?(binding["mcp_id"]) ->
          call_as_requester(
            binding,
            call,
            opts,
            operation_id(binding["alias"] || binding_alias, tool_alias),
            ctx
          )

        render_wait?(binding, tool_name, args) ->
          wait_for_render(fn -> call.([]) end, wait_deadline(ctx))

        true ->
          call.([])
      end
    end
  end

  # A service where each person signs in with their own account: the call runs
  # as the person who asked for the turn, with that person's token only. A
  # person not signed in (or whose sign-in the server refuses) gets a sign-in
  # link, and the call stays open until they have used it
  # (`SalixAgent.Tools.MCP`). Work no person asked for is refused.
  defp call_as_requester(binding, call, opts, operation_id, ctx, attempts \\ 2) do
    with {:ok, requester} <- requester_principal(ctx) do
      case Credentials.requester_headers(binding, requester) do
        {:ok, headers} ->
          case call.(auth_headers: headers) do
            {:error, :requester_unauthorized} ->
              :ok = Credentials.requester_sign_in_rejected(binding, requester)
              sign_in(binding, call, requester, opts, operation_id, ctx, attempts)

            # The person is signed in; the server does not let them do this.
            # Signing in again changes nothing, so their sign-in stays.
            {:error, :requester_forbidden} ->
              {:error, "the MCP server does not allow this person to make this call"}

            result ->
              result
          end

        {:error, :sign_in_required} ->
          sign_in(binding, call, requester, opts, operation_id, ctx, attempts)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp sign_in(binding, call, requester, opts, operation_id, ctx, attempts) do
    waiter = %{
      "agent_id" => opts[:agent_id],
      "session_id" => opts[:session_id],
      "tool_call_id" => opts[:tool_call_id],
      "tool_name" => operation_id
    }

    case Credentials.request_requester_sign_in(binding, requester, waiter) do
      # The sign-in ended as this call asked for it: ask once more.
      {:ok, %{"status" => "signed_in"}} when attempts > 1 ->
        call_as_requester(binding, call, opts, operation_id, ctx, attempts - 1)

      {:ok, %{"status" => "sign_in_required"} = pending} ->
        {:ok, pending}

      {:ok, _other} ->
        {:error, "the sign-in could not start; ask again"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp person_key(origin) do
    case SalixAgent.OAuthCredentials.origin_person(origin) do
      key when is_binary(key) and key != "" -> {:ok, key}
      _ -> {:error, "the person who asked is not known"}
    end
  end

  # The person is the turn's sealed requester, never a model argument.
  defp requester_principal(ctx) do
    refusal =
      "This service runs only as the person who asked, with their own account. It cannot run for a schedule, a Loop or other work no person asked for in this turn."

    if unattended?(ctx) do
      {:error, refusal}
    else
      origin = SalixStore.ActingPerson.origin(ctx)

      case SalixAgent.Principal.from_origin(origin) do
        {:comma_user, _} -> person_key(origin)
        {:provider_user, _, _} -> person_key(origin)
        _nobody -> {:error, refusal}
      end
    end
  end

  # Blender's `job` wait: the desktop app holds one request at most 20 s
  # (client_mcp answers within 30 s), so a render's end is waited for here, in
  # the same tool call, by asking again while the job runs and time is left in
  # this call's deadline. The model is not woken in between. At the deadline the
  # job is still running and keeps its id; nothing here stops or restarts it.
  @render_wait_slice_ms 30_000
  @render_wait_budget_ms 540_000
  @render_wait_min_hold_ms 5_000

  defp render_wait?(binding, "job", args) do
    binding["mcp_id"] == SalixMCP.Builtins.blender_mcp_id() and is_map(args) and
      (args["op"] || args[:op]) == "wait"
  end

  defp render_wait?(_binding, _tool_name, _args), do: false

  defp wait_deadline(ctx) do
    now = SystemsClock.monotonic_time(:millisecond)
    budget = now + @render_wait_budget_ms

    case ctx[:tool_deadline_ms] || ctx["tool_deadline_ms"] do
      deadline when is_integer(deadline) -> min(deadline, budget)
      _ -> budget
    end
  end

  defp wait_for_render(call, deadline) do
    started = SystemsClock.monotonic_time(:millisecond)
    result = call.()
    now = SystemsClock.monotonic_time(:millisecond)

    # A running answer that came back at once did not wait (an older app):
    # asking again would only spin.
    if running_job?(result) and now - started >= @render_wait_min_hold_ms and
         deadline - now > @render_wait_slice_ms,
       do: wait_for_render(call, deadline),
       else: result
  end

  defp running_job?({:ok, %{"status" => "completed", "raw" => %{"structuredContent" => job}}})
       when is_map(job),
       do: job["state"] == "running"

  defp running_job?(_result), do: false

  # A Comma desktop app's own MCP (the Mac apps: a person's calendar, messages
  # and mail) runs only for the requests of the member who owns the device it
  # reaches, never for another member's turn or for work no person asked for.
  # The device's owner decides, not a field of the binding.
  defp requester_owns(binding, ctx) do
    if client_binding?(binding) do
      with false <- unattended?(ctx),
           {:ok, owner} <- device_owner(binding),
           {:ok, ^owner} <- requester(ctx) do
        :ok
      else
        _ ->
          {:error,
           "This MCP runs on one member's own Mac. Only that member's own requests can use it, not another member's or work no person asked for."}
      end
    else
      :ok
    end
  end

  defp enforce_slack_mcp_policy(scope, binding, tool_name, agent_id, ctx) do
    if binding["mcp_id"] != SalixMCP.Builtins.slack_mcp_id() do
      :ok
    else
      case SalixStore.OAuth.LarkSuite.OrgPolicy.for_group(scope.group_id) do
        {:error, :org_policy_unavailable} ->
          {:tool_result,
           slack_policy_failure(
             "org_policy_unavailable",
             "Organization member IM policy is currently unavailable; refusing Slack MCP call fail-closed."
           )}

        {:ok, {:team, policy}} ->
          cond do
            tool_name in @slack_send_tools and
                SalixStore.OAuth.LarkSuite.OrgPolicy.capability_disabled?(policy, "im_speak") ->
              {:tool_result,
               slack_policy_failure(
                 "capability_disabled_by_org_policy",
                 "Organization policy disables im_speak; cannot send or schedule Slack messages."
               )}

            tool_name in @slack_send_tools ->
              {:tool_result,
               slack_policy_failure(
                 "use_personal_im_send_message",
                 "In Team Workspaces, Slack messages must be sent via personal_im.send_message so Router-only isolation and organization attribution policy are enforced."
               )}

            SalixStore.OAuth.LarkSuite.OrgPolicy.capability_disabled?(policy, "im_read") and
                not String.contains?(tool_name, "canvas") ->
              {:tool_result,
               slack_policy_failure(
                 "capability_disabled_by_org_policy",
                 "Organization policy disables im_read; cannot read Slack messages or channels."
               )}

            true ->
              :ok
          end

        {:ok, :not_team} ->
          enforce_non_team_slack_send(scope, tool_name, agent_id, ctx)
      end
    end
  end

  defp enforce_non_team_slack_send(scope, tool_name, agent_id, ctx) do
    if tool_name in @slack_send_tools do
      personal_mode? =
        SalixAgent.PersonalIMSendPort.impl() != nil and
          SalixAgent.PersonalIMSendPort.workspace_policy_mode(scope.tenant_id, scope.group_id) ==
            :personal

      cond do
        personal_mode? ->
          if is_binary(
               SalixAgent.Tools.PersonalIMSend.verified_personal_owner_principal(
                 Map.put_new(ctx, :agent_id, agent_id)
               )
             ) do
            :ok
          else
            {:tool_result,
             slack_policy_failure(
               "direct_owner_required",
               "Only the Workspace owner's direct turns, verified 1:1 personal channels, or owner-created schedules/loops may send Slack messages."
             )}
          end

        unattended?(ctx) or passive_handoff?(ctx) ->
          {:tool_result,
           slack_policy_failure(
             "direct_owner_required",
             "Automated or passive turns cannot send Slack messages."
           )}

        true ->
          :ok
      end
    else
      :ok
    end
  end

  defp passive_handoff?(ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}
    provider = to_string(origin["provider"] || origin[:provider] || "")
    task_schedule = origin["task_schedule"] || origin[:task_schedule]

    origin["proactive_handoff"] == true or
      origin[:proactive_handoff] == true or
      provider == "routine" or
      not is_nil(task_schedule)
  end

  defp slack_policy_failure(code, message) do
    {:tool_failure, Jason.encode!(%{"code" => code, "message" => message}), code,
     "user_reportable", message, []}
  end

  # A schedule fire or a Loop wake carries the principal sealed when it was
  # created (SalixAgent.Principal.from_origin/1), but no person asks for it when it runs.
  defp unattended?(ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}
    to_string(origin["provider"] || origin[:provider] || "") in ["schedule", "loop"]
  end

  defp client_binding?(binding) do
    SalixMCP.Builtins.client_mcp_id?(binding["mcp_id"]) or
      client_target?(to_string(binding["target_ref"] || ""))
  end

  defp device_owner(binding) do
    with "device" <- binding["placement"],
         {:ok, %{"device_id" => device_id}} when is_binary(device_id) <-
           SalixEnv.Control.device_runtime_binding_status(
             binding["device_runtime_id"],
             binding["tenant_id"],
             binding["group_id"]
           ),
         {:ok, device} <-
           SalixEnv.Registry.get_device(binding["tenant_id"], binding["group_id"], device_id),
         owner when is_binary(owner) and owner != "" <-
           device["owner_user_id"] || get_in(device, ["meta", "owner_user_id"]) do
      {:ok, owner}
    else
      _ -> {:error, :device_owner_unknown}
    end
  end

  # The product that owns the Group maps provider users (Slack, WeChat, ...) to
  # its users; without one, only a direct Comma user counts.
  defp requester(ctx) do
    case SystemsRuntime.get_env(:salix_mcp, :requester_mod) do
      nil ->
        case SalixAgent.Principal.from_origin(SalixStore.ActingPerson.origin(ctx)) do
          {:comma_user, user_id} -> {:ok, user_id}
          _ -> {:error, :requester_required}
        end

      mod ->
        mod.requester(ctx)
    end
  end

  @impl true
  def cancel_tool_call(agent_id, "mcp." <> rest, tool_call_id, reason, _ctx) do
    with [binding_alias, _tool_alias] <- String.split(rest, ".", parts: 2),
         {:ok, scope} <- Store.scope_for_agent(agent_id),
         {:ok, binding} <-
           Store.find_binding_by_alias(scope.tenant_id, scope.group_id, binding_alias) do
      Gateway.cancel_tool_call(
        scope.tenant_id,
        scope.group_id,
        binding["binding_id"],
        tool_call_id,
        reason
      )
    else
      _ -> :ok
    end
  end

  @impl true
  def list_resources(agent_id, binding_id) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      Gateway.list_resources(scope.tenant_id, scope.group_id, binding_id)
    end
  end

  @impl true
  def read_resource(agent_id, binding_id, uri) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      Gateway.read_resource(scope.tenant_id, scope.group_id, binding_id, uri)
    end
  end

  @impl true
  def list_prompts(agent_id, binding_id) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      Gateway.list_prompts(scope.tenant_id, scope.group_id, binding_id)
    end
  end

  @impl true
  def get_prompt(agent_id, binding_id, name, args) do
    with {:ok, scope} <- Store.scope_for_agent(agent_id) do
      Gateway.get_prompt(scope.tenant_id, scope.group_id, binding_id, name, args)
    end
  end

  defp binding_tool_entries(binding) do
    binding_alias = binding["alias"] || binding["binding_id"]
    tools = get_in(binding, ["connection", "discovered", "tools"]) || []

    tools
    |> tool_alias_entries()
    |> Enum.map(fn {tool, alias_name} ->
      tool_name = to_string(tool["name"] || "")
      op_id = operation_id(binding_alias, alias_name)

      %{
        "name" => op_id,
        "summary" => to_string(tool["description"] || tool["title"] || tool_name),
        "manual" => operation_manual(binding, tool),
        "input_schema" => tool["inputSchema"] || tool["input_schema"] || %{"type" => "object"},
        "examples" => operation_examples(op_id, tool),
        "manual_available" => true,
        "helpable" => true,
        "callable" => binding["enabled"] != false
      }
      |> Map.put("safety", if(ExternalAccess.read_only?(tool), do: "read", else: "write"))
      |> then(fn entry ->
        if ExternalAccess.external_safe?(binding, tool),
          do: Map.put(entry, "external_safe", true),
          else: entry
      end)
    end)
  end

  defp put_operation_ids(binding) do
    binding_alias = binding["alias"] || binding["binding_id"]
    tools = get_in(binding, ["connection", "discovered", "tools"]) || []

    tools =
      tools
      |> tool_alias_entries()
      |> Enum.map(fn {tool, alias_name} ->
        tool
        |> Map.put("tool_alias", alias_name)
        |> Map.put("operation_id", operation_id(binding_alias, alias_name))
      end)

    connection = Map.get(binding, "connection", %{})
    discovered = Map.get(connection, "discovered", %{})

    binding
    |> Map.put(
      "connection",
      Map.put(connection, "discovered", Map.put(discovered, "tools", tools))
    )
  end

  defp resolve_tool_name(binding, tool_alias) do
    tools = get_in(binding, ["connection", "discovered", "tools"]) || []

    case Enum.find(tool_alias_entries(tools), fn {_tool, alias_name} ->
           alias_name == tool_alias
         end) do
      {%{"name" => name}, _alias_name} when is_binary(name) and name != "" ->
        {:ok, name}

      _ ->
        {:error, tool_not_found(binding)}
    end
  end

  # The Mac apps list only the tools of the apps the user turned on: a missing tool
  # is an app turned off, which reconnecting cannot change.
  defp tool_not_found(%{"target_ref" => "client:" <> _}),
    do:
      "This app is turned off on the user's Mac. Ask the user to turn it on in Comma > Plugins > Mac apps on that Mac."

  defp tool_not_found(_binding),
    do:
      "MCP tool not found in binding discovery cache; reconnect the binding with mcp_manager.reconnect or inspect mcp.list"

  defp operation_id(binding_alias, tool_alias), do: "mcp." <> binding_alias <> "." <> tool_alias

  defp tool_alias(name) do
    name
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_-]+/, "_")
    |> String.trim("_-")
    |> case do
      "" -> "tool"
      value -> value
    end
  end

  defp tool_alias_entries(tools) do
    aliases =
      tools
      |> Enum.map(fn tool -> {tool, tool_alias(tool["name"])} end)

    counts =
      aliases
      |> Enum.map(fn {_tool, alias_name} -> alias_name end)
      |> Enum.frequencies()

    Enum.map(aliases, fn {tool, alias_name} ->
      alias_name =
        if counts[alias_name] > 1 do
          alias_name <> "_" <> short_hash(tool["name"])
        else
          alias_name
        end

      {tool, alias_name}
    end)
  end

  defp short_hash(value) do
    :crypto.hash(:sha256, to_string(value || ""))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 8)
  end

  defp operation_manual(binding, tool) do
    [
      to_string(tool["description"] || tool["title"] || tool["name"] || ""),
      "MCP binding: #{binding["alias"] || binding["binding_id"]}",
      "Binding id: #{binding["binding_id"]}",
      "Placement: #{binding["placement"]}",
      "Connection status: #{get_in(binding, ["connection", "status"]) || "configured"}",
      "Call parameters are the MCP tool arguments. Use mcp_manager.reconnect if discovery is stale."
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp operation_examples(op_id, tool) do
    schema = tool["inputSchema"] || tool["input_schema"] || %{"type" => "object"}
    params = example_params(schema)

    %{
      "internal_llm" => %{"tool" => "call", "arguments" => %{"tool" => op_id, "params" => params}},
      "script" => %{
        "call" =>
          "sf_host_call(\"salix.call\", " <>
            Jason.encode!(%{"tool" => op_id, "args" => params}) <> ", 20000)"
      }
    }
  end

  defp example_params(%{"properties" => props, "required" => required})
       when is_map(props) and is_list(required) do
    required
    |> Enum.map(&to_string/1)
    |> Map.new(fn key -> {key, example_value(props[key] || %{})} end)
  end

  defp example_params(_schema), do: %{}

  defp example_value(%{"type" => "array"}), do: []
  defp example_value(%{"type" => "object"}), do: %{}
  defp example_value(%{"type" => "boolean"}), do: true
  defp example_value(%{"type" => "integer"}), do: 1
  defp example_value(%{"type" => "number"}), do: 1
  defp example_value(_), do: "value"

  defp provider_binding_state(binding) do
    %{
      "binding_id" => binding["binding_id"],
      "alias" => binding["alias"],
      "enabled" => binding["enabled"],
      "placement" => binding["placement"],
      "revision" => binding["revision"],
      "protocol_version" => get_in(binding, ["connection", "protocol_version"]),
      "capabilities" => get_in(binding, ["connection", "capabilities"]) || %{},
      "server_info" => get_in(binding, ["connection", "server_info"]) || %{},
      "status" => get_in(binding, ["connection", "status"]),
      "discovery_revision" => get_in(binding, ["connection", "discovery_revision"])
    }
  end

  defp agent_binding_projection(binding) do
    binding
    |> Map.drop(["root_grants", "external_access"])
    |> Map.update("connection", %{}, &agent_connection_projection/1)
    |> Map.update("execution_profile", %{}, &agent_execution_profile/1)
    |> Map.update("oauth_binding_refs", %{}, &agent_oauth_refs/1)
    |> Map.put("root_grants_configured", root_grants_configured?(binding))
  end

  defp agent_connection_projection(connection) when is_map(connection) do
    connection
    |> Map.drop(["last_error"])
    |> Map.update("discovered", %{}, &agent_discovered_projection/1)
  end

  defp agent_connection_projection(_connection), do: %{}

  defp agent_discovered_projection(discovered) when is_map(discovered) do
    %{
      "tools" =>
        discovered
        |> Map.get("tools", [])
        |> List.wrap()
        |> Enum.map(&agent_tool_projection/1),
      "resources" =>
        discovered
        |> Map.get("resources", [])
        |> List.wrap()
        |> Enum.map(&agent_resource_projection/1),
      "prompts" =>
        discovered
        |> Map.get("prompts", [])
        |> List.wrap()
        |> Enum.map(&agent_prompt_projection/1)
    }
  end

  defp agent_discovered_projection(_discovered),
    do: %{"tools" => [], "resources" => [], "prompts" => []}

  defp agent_tool_projection(tool) when is_map(tool) do
    tool
    |> Map.take(["name", "title", "description", "tool_alias", "operation_id"])
    |> Map.put("manual_available", true)
  end

  defp agent_tool_projection(tool),
    do: %{"name" => to_string(tool), "manual_available" => true}

  defp agent_resource_projection(resource) when is_map(resource) do
    Map.take(resource, ["uri", "name", "title", "description", "mimeType", "mime_type"])
  end

  defp agent_resource_projection(resource),
    do: %{"uri" => to_string(resource)}

  defp agent_prompt_projection(prompt) when is_map(prompt) do
    Map.take(prompt, ["name", "title", "description"])
  end

  defp agent_prompt_projection(prompt),
    do: %{"name" => to_string(prompt)}

  defp agent_execution_profile(profile) when is_map(profile) do
    profile
    |> Map.drop(["filesystem_roots"])
    |> Map.put("filesystem_roots_configured", filesystem_roots_configured?(profile))
  end

  defp agent_execution_profile(_profile), do: %{}

  defp agent_oauth_refs(refs) when is_map(refs) do
    Map.new(refs, fn {name, ref} ->
      ref =
        case ref do
          %{} = map ->
            Map.drop(map, [
              "value",
              "token",
              "access_token",
              "refresh_token",
              "id_token",
              "secret",
              "client_secret",
              "password",
              "api_key",
              "authorization"
            ])

          value ->
            value
        end

      {name, ref}
    end)
  end

  defp agent_oauth_refs(_refs), do: %{}

  defp root_grants_configured?(binding), do: List.wrap(binding["root_grants"]) != []
  defp filesystem_roots_configured?(profile), do: List.wrap(profile["filesystem_roots"]) != []

  defp provider_revision(binding_states) do
    binding_states
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value
end
