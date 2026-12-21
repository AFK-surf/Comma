defmodule SalixMCP.SlackMcpToolsTest do
  use SystemsClock.Case, async: false

  alias SalixMCP.{Builtins, Provider}

  setup do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "router"
      })

    agent_id = router["agent_id"]

    tools = [
      %{
        "name" => "slack_read_channel",
        "description" => "Read channel history",
        "annotations" => %{"readOnlyHint" => true}
      },
      %{
        "name" => "slack_search_public",
        "description" => "Search public messages",
        "annotations" => %{"readOnlyHint" => true}
      },
      %{"name" => "slack_send_message", "description" => "Send a Slack message"},
      %{"name" => "slack_send_message_draft", "description" => "Create a message draft"},
      %{"name" => "slack_schedule_message", "description" => "Schedule a message"},
      %{"name" => "slack_create_canvas", "description" => "Create a canvas"},
      %{"name" => "slack_update_canvas", "description" => "Update a canvas"}
    ]

    binding_id = "mcpb_slack_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    connection = %{
      "binding_id" => binding_id,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "mcp_id" => Builtins.slack_mcp_id(),
      "status" => "ready",
      "discovered" => %{
        "tools" => tools,
        "resources" => [],
        "prompts" => []
      }
    }

    binding = %{
      "binding_id" => binding_id,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "mcp_id" => Builtins.slack_mcp_id(),
      "alias" => "slack",
      "target_ref" => "remote:slack",
      "placement" => "server",
      "enabled" => true
    }

    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_mcp_group_binding(tenant_id, group_id, binding_id),
        Jason.encode!(binding)
      )

    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
        Jason.encode!(connection)
      )

    %{agent_id: agent_id, tenant_id: tenant_id, group_id: group_id}
  end

  defmodule PolicyFakeWorkspaces do
    def get_by_group(gid) do
      cond do
        gid == :persistent_term.get({__MODULE__, :team_group_id}, nil) ->
          {:ok, %{"kind" => "team", "org_id" => "org-slack-mcp-1"}}

        gid == :persistent_term.get({__MODULE__, :personal_group_id}, nil) ->
          {:ok, %{"kind" => "standard", "status" => "active"}}

        true ->
          {:error, :not_found}
      end
    end

    def sole_owner_user_id(gid) do
      if gid == :persistent_term.get({__MODULE__, :personal_group_id}, nil),
        do: {:ok, "usr_owner_1"},
        else: {:error, :not_found}
    end
  end

  defmodule PolicyFakeCftBridge do
    def member_im_policy(_org_id) do
      case :persistent_term.get({__MODULE__, :mode}, :ok) do
        {:disabled, caps} ->
          {:ok,
           %{
             require_directory_email_match: false,
             personal_im_attribution_suffix: false,
             disabled_personal_im_capabilities: caps
           }}

        :unavailable ->
          {:error, :bft_subsystem_unavailable}
      end
    end
  end

  defmodule PersonalFakePort do
    def workspace_policy_mode(_tenant_id, _group_id), do: :personal
    def sole_owner_principal(_tenant_id, _group_id), do: {:ok, "comma_user|usr_owner_1"}
    def personal_task_allowed?(_tenant_id, _group_id, _conv_id, _owner), do: true
  end

  test "discovery exposes official Slack MCP messaging and write tools alongside read tools", %{
    agent_id: agent_id
  } do
    assert {:ok, entries} = Provider.dynamic_disclosure_entries(agent_id)
    names = Enum.map(entries, & &1["name"])

    assert "mcp.slack.slack_read_channel" in names
    assert "mcp.slack.slack_search_public" in names
    assert "mcp.slack.slack_send_message" in names
    assert "mcp.slack.slack_send_message_draft" in names
    assert "mcp.slack.slack_schedule_message" in names
    assert "mcp.slack.slack_create_canvas" in names
    assert "mcp.slack.slack_update_canvas" in names

    assert {:ok, "read"} = Provider.operation_safety(agent_id, "mcp.slack.slack_read_channel")
    assert {:ok, "write"} = Provider.operation_safety(agent_id, "mcp.slack.slack_send_message")

    assert {:ok, [binding]} = Provider.list_bindings(agent_id)
    listed = get_in(binding, ["connection", "discovered", "tools"]) |> Enum.map(& &1["name"])
    assert "slack_send_message" in listed
    assert "slack_read_channel" in listed
  end

  test "Provider.call_tool enforces Team Workspace org policy and Personal passive-turn refusal on official Slack MCP",
       %{agent_id: agent_id, group_id: group_id} do
    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    prev_cft = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
    prev_port = SystemsRuntime.get_env(:salix_agent, :personal_im_send_mod)

    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, PolicyFakeWorkspaces)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, PolicyFakeCftBridge)

    on_exit(fn ->
      :persistent_term.erase({PolicyFakeWorkspaces, :team_group_id})
      :persistent_term.erase({PolicyFakeWorkspaces, :personal_group_id})
      :persistent_term.erase({PolicyFakeCftBridge, :mode})

      for {app, key, prev} <- [
            {:salix_agent, :workspaces_mod, prev_ws},
            {:comma_core, :cft_bridge_mod, prev_cft},
            {:salix_agent, :personal_im_send_mod, prev_port}
          ] do
        if is_nil(prev),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, prev)
      end
    end)

    # Team Workspace: disabled: [] redirects send & schedule to personal_im.send_message
    :persistent_term.put({PolicyFakeWorkspaces, :team_group_id}, group_id)
    :persistent_term.put({PolicyFakeCftBridge, :mode}, {:disabled, []})

    for tool <- ["slack_send_message", "slack_schedule_message"] do
      assert {:tool_result,
              {:tool_failure, _json, "use_personal_im_send_message", "user_reportable", msg, []}} =
               Provider.call_tool(agent_id, "slack", tool, %{}, %{})

      assert msg =~ "personal_im.send_message"
    end

    # Team Workspace: im_speak disabled refuses send & schedule
    :persistent_term.put({PolicyFakeCftBridge, :mode}, {:disabled, ["im_speak"]})

    for tool <- ["slack_send_message", "slack_schedule_message"] do
      assert {:tool_result,
              {:tool_failure, _json, "capability_disabled_by_org_policy", "user_reportable", msg,
               []}} = Provider.call_tool(agent_id, "slack", tool, %{}, %{})

      assert msg =~ "im_speak"
    end

    # Team Workspace: im_read disabled refuses read tools
    :persistent_term.put({PolicyFakeCftBridge, :mode}, {:disabled, ["im_read"]})

    assert {:tool_result,
            {:tool_failure, _json, "capability_disabled_by_org_policy", "user_reportable",
             read_msg, []}} =
             Provider.call_tool(agent_id, "slack", "slack_read_channel", %{}, %{})

    assert read_msg =~ "im_read"

    # Team Workspace: org policy unavailable fails closed
    :persistent_term.put({PolicyFakeCftBridge, :mode}, :unavailable)

    assert {:tool_result,
            {:tool_failure, _json, "org_policy_unavailable", "user_reportable", unavail_msg, []}} =
             Provider.call_tool(agent_id, "slack", "slack_read_channel", %{}, %{})

    assert unavail_msg =~ "unavailable"

    # Personal Workspace: passive handoff and unattributed turns refused on send/schedule
    :persistent_term.erase({PolicyFakeWorkspaces, :team_group_id})
    :persistent_term.put({PolicyFakeWorkspaces, :personal_group_id}, group_id)
    SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, PersonalFakePort)

    passive_ctx = %{
      agent_id: agent_id,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "proactive_handoff" => true,
           "principal_ref" => %{"kind" => "comma_user", "subject_id" => "usr_owner_1"}
         }, nil}
    }

    for ctx <- [%{acting: :none}, passive_ctx],
        tool <- ["slack_send_message", "slack_schedule_message"] do
      assert {:tool_result,
              {:tool_failure, _json, "direct_owner_required", "user_reportable", _msg, []}} =
               Provider.call_tool(agent_id, "slack", tool, %{}, ctx)
    end
  end
end
