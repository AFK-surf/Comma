defmodule SalixWeb.MCPExternalAccessTest do
  @moduledoc """
  An MCP tool in a chat with outside members: only one an administrator marked
  and the server declares read-only runs, and each call tells the server, in a
  signed header, which chat asks. A scripted streamable HTTP server stands in
  for the organization's own.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.TestSupport.BanditServer
  alias SalixMCP.{Gateway, Provider, Store}

  @secret "a-signing-secret-of-thirty-two-bytes"

  defmodule Server do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def calls, do: Agent.get(__MODULE__, &Enum.reverse/1)

    # Every tool call is answered with this HTTP status instead.
    def refuse(status), do: SystemsRuntime.PersistentTerm.put(__MODULE__, status)
    def accept, do: SystemsRuntime.PersistentTerm.erase(__MODULE__)

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      rpc = if raw == "", do: %{}, else: Jason.decode!(raw)

      if rpc["method"] == "tools/call",
        do: Agent.update(__MODULE__, &[{rpc["params"], Map.new(conn.req_headers)} | &1])

      refused =
        if rpc["method"] == "tools/call", do: SystemsRuntime.PersistentTerm.get(__MODULE__, nil)

      case result(rpc["method"]) do
        nil ->
          send_resp(conn, 202, "")

        _result when is_integer(refused) ->
          conn
          |> put_resp_header("www-authenticate", ~s(Bearer error="invalid_token"))
          |> send_resp(refused, "no")

        result ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{"jsonrpc" => "2.0", "id" => rpc["id"], "result" => result})
          )
      end
    end

    defp result("initialize"),
      do: %{
        "protocolVersion" => "2025-06-18",
        "capabilities" => %{"tools" => %{}},
        "serverInfo" => %{"name" => "Orders", "version" => "1"}
      }

    defp result("tools/list"),
      do: %{
        "tools" => [
          tool("lookup", true),
          tool("audit", true),
          tool("refund", false)
        ]
      }

    defp result("tools/call"),
      do: %{"content" => [%{"type" => "text", "text" => "order 20261 shipped"}]}

    defp result(_other), do: nil

    defp tool(name, read_only),
      do: %{
        "name" => name,
        "description" => name,
        "inputSchema" => %{"type" => "object"},
        "annotations" => %{"readOnlyHint" => read_only}
      }
  end

  setup do
    keys = [{:salix_store, :s3_backend}, {:salix_mcp, :allow_private_http_targets}]
    previous = for {app, key} <- keys, do: {app, key, SystemsRuntime.get_env(app, key)}

    on_exit(fn ->
      Server.accept()
      SalixAgent.TestSupport.stop_all_agents()

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_mcp, :allow_private_http_targets, true)
    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(Server)
    port = BanditServer.start_plug!(Server)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)

    agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{"role" => "worker"})

    {:ok, definition} =
      Store.create_definition(%{
        "tenant_id" => tenant,
        "name" => "Orders",
        "server_metadata" => %{
          "remotes" => [%{"type" => "streamable-http", "url" => "http://127.0.0.1:#{port}/mcp"}]
        }
      })

    [%{"target_ref" => target_ref}] = definition["server_metadata"]["remotes"]

    {:ok, binding} =
      Gateway.create_binding(tenant, group, %{
        "mcp_id" => definition["mcp_id"],
        "target_ref" => target_ref,
        "placement" => "server",
        "alias" => "orders",
        "enabled" => true
      })

    id = binding["binding_id"]
    {:ok, _refreshed} = Gateway.refresh_binding(tenant, group, id)
    {:ok, tenant: tenant, group: group, agent: agent["agent_id"], binding: id}
  end

  defp mark(ctx, access),
    do: Gateway.update_binding(ctx.tenant, ctx.group, ctx.binding, %{"external_access" => access})

  defp marked(ctx, tools \\ ["lookup", "refund"]) do
    {:ok, binding} = mark(ctx, %{"tools" => tools, "signing_secret" => @secret})
    {:ok, _refreshed} = Gateway.refresh_binding(ctx.tenant, ctx.group, ctx.binding)
    binding
  end

  # The round of an external Telegram chat, answering Lin's message.
  defp chat_round(chat_type) do
    %{
      session_id: "ses_external",
      tool_call_id: "call_1",
      privacy_cft_policy: :external,
      group_triage_policy: :ordinary,
      privacy_cft_scope: %{
        "provider" => "telegram",
        "connect_id" => "con_tg",
        "chat_id" => "-1001",
        "chat_type" => chat_type,
        "external" => true
      },
      acting:
        {:person,
         %{
           "provider" => "telegram",
           "principal_ref" => %{
             "namespace" => "telegram_user",
             "connect_id" => "con_tg",
             "subject_id" => "42"
           }
         }, "msg_1"}
    }
  end

  defp triage_round do
    %{
      session_id: "ses_triage",
      tool_call_id: "call_1",
      privacy_cft_policy: :ordinary,
      group_triage_policy: :read_only,
      acting: chat_round("p2p").acting,
      trusted_origins: [
        %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "conversation_id" => "cnv1_own",
          "group_triage" => %{
            "provider" => "feishu",
            "connect_id" => "con_fs",
            "chat_id" => "oc_1",
            "chat_type" => "p2p",
            "thread_key" => "",
            "external" => true
          }
        }
      ]
    }
  end

  defp origin(headers) do
    value = headers["x-comma-origin"]

    assert headers["x-comma-origin-signature"] ==
             "sha256=" <>
               (:crypto.mac(:hmac, :sha256, @secret, value) |> Base.encode16(case: :lower))

    value |> Base.url_decode64!(padding: false) |> Jason.decode!()
  end

  test "a marked read-only tool gets the signed chat; only a private chat names its sender",
       ctx do
    marked(ctx)

    assert {:ok, %{"content" => content}} =
             Provider.call_tool(
               ctx.agent,
               "orders",
               "lookup",
               %{"order" => "20261"},
               chat_round("p2p")
             )

    assert content =~ "shipped"
    assert [{%{"name" => "lookup"}, headers}] = Server.calls()
    private = origin(headers)

    assert Map.delete(private, "issued_at") == %{
             "tenant_id" => ctx.tenant,
             "tool" => "lookup",
             "provider" => "telegram",
             "connect_id" => "con_tg",
             "chat_id" => "-1001",
             "external" => true,
             "sender_id" => "42"
           }

    assert is_integer(private["issued_at"])

    # A group chat, a chat of unknown kind and a triage batch name nobody, even
    # though one person wrote.
    for {round, chat} <- [
          {chat_round("group"), "-1001"},
          {chat_round(nil), "-1001"},
          {triage_round(), "oc_1"}
        ] do
      assert {:ok, _result} = Provider.call_tool(ctx.agent, "orders", "lookup", %{}, round)
      {_params, headers} = List.last(Server.calls())
      origin = origin(headers)
      assert origin["chat_id"] == chat
      assert origin["external"] == true
      refute Map.has_key?(origin, "sender_id")
    end
  end

  test "a server that refuses or fails an external chat's call leaves the shared connection as it was",
       ctx do
    marked(ctx)
    ordinary = %{chat_round("p2p") | privacy_cft_policy: :ordinary}
    assert {:ok, _result} = Provider.call_tool(ctx.agent, "orders", "refund", %{}, ordinary)

    state = fn ->
      {:ok, binding, _definition, connection} =
        Store.get_binding_with_definition(ctx.tenant, ctx.group, ctx.binding)

      {binding, connection}
    end

    before = state.()

    for status <- [401, 403, 500, 503] do
      Server.refuse(status)
      result = Provider.call_tool(ctx.agent, "orders", "lookup", %{}, chat_round("p2p"))

      if status in [401, 403],
        do: assert({:error, "the MCP server refused this external chat"} = result),
        else: assert({:ok, %{"status" => _unavailable, "ambiguous_delivery" => _}} = result)

      assert state.() == before
    end

    # A person's own call: only a refused sign-in asks them to sign in again.
    for {status, answer} <- [{401, :requester_unauthorized}, {403, :requester_forbidden}] do
      Server.refuse(status)

      assert {:error, ^answer} =
               Gateway.call_tool(ctx.tenant, ctx.group, ctx.binding, "lookup", %{},
                 auth_headers: %{"Authorization" => "Bearer theirs"}
               )

      assert state.() == before
    end

    # The Group's own calls go on through the same connection.
    Server.accept()

    assert {:ok, %{"content" => content}} =
             Provider.call_tool(ctx.agent, "orders", "refund", %{}, ordinary)

    assert content =~ "shipped"

    # Control: the Group's own refused call does mark it.
    Server.refuse(500)
    _ = Provider.call_tool(ctx.agent, "orders", "refund", %{}, ordinary)
    assert state.() != before
  end

  test "a person of another connect is not the private chat's sender", ctx do
    marked(ctx)

    ctx_round =
      put_in(chat_round("p2p"), [:privacy_cft_scope, "connect_id"], "con_other")

    assert {:ok, _result} = Provider.call_tool(ctx.agent, "orders", "lookup", %{}, ctx_round)
    [{_params, headers}] = Server.calls()
    refute Map.has_key?(origin(headers), "sender_id")
  end

  test "nothing else of the server is offered or run for an external chat", ctx do
    # Not marked at all.
    assert {:error, _refused} =
             Provider.call_tool(ctx.agent, "orders", "lookup", %{}, chat_round("p2p"))

    marked(ctx)
    {:ok, entries} = Provider.dynamic_disclosure_entries(ctx.agent)

    assert for(%{"external_safe" => true} = entry <- entries, do: entry["name"]) ==
             ["mcp.orders.lookup"]

    # Not named (audit), named but not read-only (refund).
    for tool <- ["audit", "refund"], round <- [chat_round("p2p"), triage_round()] do
      assert {:error, _refused} = Provider.call_tool(ctx.agent, "orders", tool, %{}, round)
    end

    # A round that is bound to no chat runs nothing.
    unbound = %{chat_round("p2p") | privacy_cft_policy: :unbound}
    assert {:error, _refused} = Provider.call_tool(ctx.agent, "orders", "lookup", %{}, unbound)

    # The mark removed after the round was made.
    {:ok, _binding} = mark(ctx, nil)

    assert {:error, _refused} =
             Provider.call_tool(ctx.agent, "orders", "lookup", %{}, chat_round("p2p"))

    assert Server.calls() == []
  end

  test "an ordinary round runs any tool, with no origin headers", ctx do
    marked(ctx)
    ordinary = %{chat_round("p2p") | privacy_cft_policy: :ordinary}
    assert {:ok, _result} = Provider.call_tool(ctx.agent, "orders", "refund", %{}, ordinary)
    assert [{%{"name" => "refund"}, headers}] = Server.calls()
    refute Map.has_key?(headers, "x-comma-origin")
  end

  test "only an administrator sets the mark, and no answer holds the secret", ctx do
    binding = marked(ctx, ["lookup"])
    assert binding["external_access"] == %{"tools" => ["lookup"], "signing_configured" => true}

    # Another list keeps the secret already set.
    assert {:ok, _binding} = mark(ctx, %{"tools" => ["audit"]})

    {:ok, stored} = Store.get_binding(ctx.tenant, ctx.group, ctx.binding)
    assert stored["external_access"] == %{"tools" => ["audit"], "signing_secret" => @secret}

    # An Agent's own change of the binding leaves the mark as it is.
    {:ok, _updated} =
      Provider.update_binding(ctx.agent, ctx.binding, %{
        "alias" => "orders2",
        "external_access" => %{
          "tools" => ["refund"],
          "signing_secret" => String.duplicate("x", 40)
        }
      })

    {:ok, stored} = Store.get_binding(ctx.tenant, ctx.group, ctx.binding)
    assert stored["external_access"] == %{"tools" => ["audit"], "signing_secret" => @secret}

    {:ok, listed} = Provider.list_bindings(ctx.agent)
    {:ok, entries} = Provider.dynamic_disclosure_entries(ctx.agent)
    public = Store.list_group_bindings(ctx.tenant, ctx.group)
    refute inspect([listed, entries, public], limit: :infinity) =~ @secret

    for bad <- [
          %{"tools" => ["lookup"], "signing_secret" => "short"},
          %{"tools" => "lookup"},
          %{"tools" => [""]},
          "lookup"
        ] do
      assert {:error, {:bad_request, _message}} = mark(ctx, bad)
    end
  end

  test "a first mark needs a secret", ctx do
    assert {:error, {:bad_request, _message}} = mark(ctx, %{"tools" => ["lookup"]})
  end
end
