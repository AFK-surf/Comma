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

    %{agent_id: agent_id}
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
end
