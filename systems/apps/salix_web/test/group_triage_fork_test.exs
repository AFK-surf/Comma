defmodule SalixWeb.GroupTriageForkTest do
  @moduledoc """
  Deterministic unit and isolation tests for `SalixWeb.GroupTriageFork`:
  fail-closed single-`trusted_origin` same-chat Router history (no adjacent-order
  inference), static tool allowlist, path/binary/list/tool-call bounds,
  external-chat isolation, fail-closed billing attribution, `anthropic_thinking`
  `provider_meta` preservation with `SalixLlm.Convert.to_anthropic/2`, zero PG
  session writes, full `EventArchive` boundaries (provider, tool, egress), and
  archive failure isolation.
  """

  use SystemsClock.Case, async: false

  alias SalixStore.Repo
  alias SalixWeb.GroupTriageFork

  @agent "agt1_2092243300810489856_2092243300810489857_2092243300810489858"
  @group "grp_fork_test"

  defmodule ArchiveRecorder do
    @moduledoc false
    @behaviour SalixAgent.EventArchive

    @impl true
    def record(fact) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_agent, :fork_test_owner),
        {:archived, fact}
      )

      :ok
    end
  end

  defmodule RaisingArchive do
    @moduledoc false
    @behaviour SalixAgent.EventArchive

    @impl true
    def record(_fact), do: raise("archive storage down")
  end

  defmodule ScriptedLLM do
    @moduledoc false
    use Agent

    def start_link(steps) when is_list(steps) do
      Agent.start_link(fn -> %{steps: steps, calls: []} end, name: __MODULE__)
    end

    def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

    def complete(messages, tools), do: complete(messages, tools, [])

    def complete(messages, tools, llm_opts) do
      Agent.get_and_update(__MODULE__, fn state ->
        call_record = %{messages: messages, tools: tools, llm_opts: llm_opts}

        case state.steps do
          [next | rest] ->
            result = if is_function(next, 3), do: next.(messages, tools, llm_opts), else: next
            {result, %{state | steps: rest, calls: [call_record | state.calls]}}

          [] ->
            {{:final, ~s({"kind":"silence","reason_code":"no_useful_addition"})},
             %{state | calls: [call_record | state.calls]}}
        end
      end)
    end
  end

  setup do
    previous =
      for key <- [:event_archive_mod, :llm, :fork_test_owner],
          do: {key, SystemsRuntime.get_env(:salix_agent, key)}

    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, ArchiveRecorder)
    SystemsRuntime.put_env(:salix_agent, :fork_test_owner, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :llm, ScriptedLLM)
    SalixAgent.EventArchive.Accumulator.create_table()

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> SystemsRuntime.delete_env(:salix_agent, key)
        {key, value} -> SystemsRuntime.put_env(:salix_agent, key, value)
      end)
    end)

    identity = %{
      tenant_id: SalixStore.Ids.tenant_id_from_agent!(@agent),
      group_id: @group,
      agent_id: @agent,
      session_id: "group_triage_fork:sgb_1",
      round_id: "sgb_1"
    }

    billing_ctx = %{
      "billing_account_id" => "acct_org_42",
      "salix_tenant_id" => identity.tenant_id,
      "salix_group_id" => @group,
      "salix_agent_id" => @agent,
      "router_agent_id" => @agent,
      "im_provider" => "slack",
      "im_connect_id" => "con_1"
    }

    {:ok, identity: identity, billing_ctx: billing_ctx}
  end

  test "internal chat admits ONLY single verifiable same-chat trusted_origin messages (no unscoped assistant inference), archives all boundaries, and creates zero salix_sessions rows",
       %{identity: identity, billing_ctx: billing_ctx} do
    {:ok, %{rows: [[sessions_before]]}} = Repo.query("SELECT count(*) FROM salix_sessions")
    {:ok, %{rows: [[records_before]]}} = Repo.query("SELECT count(*) FROM salix_session_records")

    files = %{
      "/OPERATOR.md" => "Role: Release coordinator for deploys.",
      "/memory/deploy.md" => "Exit 137 on staging means OOM; bump memory to 4Gi.",
      "/org/runbook.md" => "Org runbook: check pod limits first.",
      "/.runtime/skills/ops/SKILL.md" => "Skill: diagnose OOM exits.",
      "/drive/secret.md" => "PRIVATE DRIVE SECRET"
    }

    owner = SystemsRuntime.Proc.self()

    file_backend = %{
      read: fn _ctx, path ->
        {:messages, pending} = Process.info(owner, :messages)

        if path == "/OPERATOR.md" do
          has_tool_call? =
            Enum.any?(pending, &match?({:archived, %{boundary: :tool_call}}, &1))

          has_tool_result? =
            Enum.any?(pending, &match?({:archived, %{boundary: :tool_result}}, &1))

          SystemsRuntime.Proc.send(owner, {:tool_archive_order, has_tool_call?, has_tool_result?})
        end

        case Map.fetch(files, path) do
          {:ok, body} -> {:ok, body, false}
          :error -> {:error, :not_found}
        end
      end,
      list: fn _ctx, _prefix -> Map.keys(files) end
    }

    same_channel_origin = %{
      "provider" => "slack",
      "provider_context" => %{
        "connect_id" => "con_1",
        "channel_id" => "C0DEPLOYS",
        "channel_type" => "channel"
      }
    }

    dm_origin = %{
      "provider" => "slack",
      "provider_context" => %{
        "connect_id" => "con_1",
        "channel_id" => "D0SECRET",
        "channel_type" => "im"
      }
    }

    other_channel_origin = %{
      "provider" => "slack",
      "provider_context" => %{
        "connect_id" => "con_1",
        "channel_id" => "C0OTHER",
        "channel_type" => "channel"
      }
    }

    # Newest-first as returned by `InternalSessionStore.recent_messages/4`:
    # mixes DM, other channel, unattributed assistant right after same-chat user,
    # runtime/tool messages, multi-origin `trusted_origins`, privacy-marked, and
    # explicitly same-chat attributed user + assistant messages.
    router_messages_newest_first = [
      %{role: "assistant", content: "DM_SECRET_ASSISTANT_REPLY", trusted_origin: dm_origin},
      %{role: "user", content: "DM_SECRET_USER_MSG", trusted_origin: dm_origin},
      %{
        role: "assistant",
        content: "I checked staging limits earlier.",
        trusted_origin: same_channel_origin
      },
      %{role: "assistant", content: "UNSCOPED_ADJACENT_ASSISTANT_MUST_DROP"},
      %{
        role: "runtime",
        content: "RUNTIME_NOTICE_MUST_DROP",
        trusted_origin: same_channel_origin
      },
      %{role: "tool", content: "TOOL_OUTPUT_MUST_DROP", trusted_origin: same_channel_origin},
      %{
        role: "assistant",
        content: "calling tool",
        trusted_origin: same_channel_origin,
        tool_calls: [%{"id" => "t1", "name" => "shell"}]
      },
      %{
        role: "user",
        content: "Staging pods have been OOMing since noon.",
        trusted_origin: same_channel_origin
      },
      %{
        role: "user",
        content: "MULTI_TRUSTED_ORIGINS_MSG",
        trusted_origins: [same_channel_origin, other_channel_origin]
      },
      %{
        role: "user",
        content: "PRIVACY_MARKED_MSG",
        trusted_origin: same_channel_origin,
        metadata: %{"privacy" => true}
      },
      %{
        role: "user",
        content: "PRIVACY_ORIGIN_LIST_MSG",
        trusted_origins: [Map.put(same_channel_origin, "privacy", true)]
      },
      %{
        role: "user",
        content: "PRIVACY_CFT_MAP_MSG",
        trusted_origin: same_channel_origin,
        metadata: %{"privacy_cft" => %{"chat_id" => "C0DEPLOYS"}}
      },
      %{role: "user", content: "UNATTRIBUTED_WEB_MSG"},
      %{role: "user", content: "OTHER_CHANNEL_USER_MSG", trusted_origin: other_channel_origin}
    ]

    start_supervised!(
      {ScriptedLLM,
       [
         {:assistant, "",
          [
            %{id: "c1", name: "list_files", args: %{"prefix" => ""}},
            %{id: "c2", name: "read_file", args: %{"path" => "/OPERATOR.md"}},
            %{id: "c3", name: "read_file", args: %{"path" => "/memory/deploy.md"}},
            %{id: "c4", name: "read_file", args: %{"path" => "/org/runbook.md"}},
            %{id: "c5", name: "read_file", args: %{"path" => "/.runtime/skills/ops/SKILL.md"}}
          ]},
         {:final,
          ~s({"kind":"reply","text":"Exit 137 is an OOM kill; bump staging memory limit to 4Gi per the deploy note."})}
       ]}
    )

    request = %{
      "provider" => "slack",
      "connect_id" => "con_1",
      "chat_id" => "C0DEPLOYS",
      "chat_name" => "deploys",
      "internal_chat?" => true,
      "messages" => [%{"message_id" => "100.1", "text" => "staging failing with exit 137"}]
    }

    assert {:ok,
            %{
              "kind" => "reply",
              "text" =>
                "Exit 137 is an OOM kill; bump staging memory limit to 4Gi per the deploy note."
            }} =
             GroupTriageFork.evaluate(
               request,
               identity,
               billing_context: billing_ctx,
               router_loader: fn @group ->
                 {:ok, %{"agent_id" => @agent, "role" => "router"}, "ses_router_main"}
               end,
               history_loader: fn @agent, "ses_router_main", 20, pick ->
                 {:ok, Enum.flat_map(router_messages_newest_first, pick)}
               end,
               llm_resolver: fn @agent, %{"agent_id" => @agent} ->
                 {:ok, %{"model" => "test-router-model"}}
               end,
               file_backend: file_backend
             )

    # Egress boundary via port callbacks uses the same fork identity.
    res = GroupTriageFork.reserve_egress(identity)

    assert :ok =
             GroupTriageFork.record_egress(
               identity,
               %{"provider" => "slack", "reply_text" => "Exit 137 is an OOM kill"},
               res
             )

    # Collect all archived facts synchronously from mailbox.
    archived =
      Stream.repeatedly(fn ->
        case Process.info(self(), :messages) do
          {:messages, msgs} ->
            if Enum.any?(msgs, &match?({:archived, _}, &1)) do
              assert_received {:archived, fact}
              fact
            else
              nil
            end

          _ ->
            nil
        end
      end)
      |> Enum.take_while(&(&1 != nil))

    # Tool calls were archived BEFORE dispatch_tool executed, and tool_results AFTER.
    assert_received {:tool_archive_order, true, false}

    boundaries = MapSet.new(archived, & &1.boundary)
    assert MapSet.member?(boundaries, :llm_request)
    assert MapSet.member?(boundaries, :llm_response)
    assert MapSet.member?(boundaries, :tool_call)
    assert MapSet.member?(boundaries, :tool_result)
    assert MapSet.member?(boundaries, :egress)

    for fact <- archived do
      assert fact.tenant_id == identity.tenant_id
      assert fact.agent_id == @agent
      assert fact.session_id == "group_triage_fork:sgb_1"
      assert fact.round_id == "sgb_1"
    end

    # Zero durable PG session rows created.
    {:ok, %{rows: [[sessions_after]]}} = Repo.query("SELECT count(*) FROM salix_sessions")
    {:ok, %{rows: [[records_after]]}} = Repo.query("SELECT count(*) FROM salix_session_records")
    assert sessions_after == sessions_before
    assert records_after == records_before

    [first_call, second_call] = ScriptedLLM.calls()
    assert first_call.llm_opts["entrypoint"] == "group_triage_fork"
    assert first_call.llm_opts["actor_type"] == "system"
    assert first_call.llm_opts["billing_context"]["billing_account_id"] == "acct_org_42"
    assert first_call.llm_opts["billing_context"]["salix_group_id"] == @group

    [_, %{role: "user", content: user_json}] = first_call.messages
    refute user_json =~ "acct_org_42"
    refute user_json =~ "DM_SECRET"
    refute user_json =~ "OTHER_CHANNEL"
    refute user_json =~ "UNATTRIBUTED"
    refute user_json =~ "UNSCOPED_ADJACENT_ASSISTANT_MUST_DROP"
    refute user_json =~ "RUNTIME_NOTICE_MUST_DROP"
    refute user_json =~ "TOOL_OUTPUT_MUST_DROP"
    refute user_json =~ "MULTI_TRUSTED_ORIGINS"
    refute user_json =~ "PRIVACY_"
    refute user_json =~ "PRIVACY_ORIGIN_LIST_MSG"
    refute user_json =~ "PRIVACY_CFT_MAP_MSG"

    payload = Jason.decode!(user_json)

    assert payload["router_recent_history"] == [
             %{"role" => "user", "text" => "Staging pods have been OOMing since noon."},
             %{"role" => "assistant", "text" => "I checked staging limits earlier."}
           ]

    tool_results =
      second_call.messages
      |> Enum.filter(&(&1.role == "tool"))
      |> Map.new(fn m -> {m.tool_call_id, Jason.decode!(m.content)} end)

    assert tool_results["c1"]["ok"] == true
    refute "/drive/secret.md" in tool_results["c1"]["files"]
    assert "/OPERATOR.md" in tool_results["c1"]["files"]
    assert tool_results["c2"]["content"] =~ "Release coordinator"
    assert tool_results["c3"]["content"] =~ "Exit 137"
    assert tool_results["c4"]["content"] =~ "Org runbook"
    assert tool_results["c5"]["content"] =~ "diagnose OOM"
  end

  test "fails closed on missing billing_account_id via SalixAgent.LLMMetering.tenant_funded_route?/1",
       %{identity: identity} do
    valid_tenant = SalixStore.Ids.new_tenant_id()

    start_supervised!(
      {ScriptedLLM,
       [
         {:final, ~s({"kind":"silence","reason_code":"no_useful_addition"})}
       ]}
    )

    request = %{"internal_chat?" => false, "messages" => [%{"text" => "hi"}]}

    # 1. Platform catalog route (even with credential_scope: "tenant") without billing_account_id -> fail closed, 0 LLM calls.
    platform_catalog_opts = %{
      "catalog_model" => "m1",
      "catalog_tenant" => valid_tenant,
      "base_url" => "catalog://",
      "platform" => true,
      "credential_scope" => "tenant"
    }

    refute SalixAgent.LLMMetering.tenant_funded_route?(platform_catalog_opts)

    assert {:error, :billing_unavailable} =
             GroupTriageFork.evaluate(
               request,
               identity,
               llm_resolver: fn _ -> {:ok, platform_catalog_opts} end
             )

    assert ScriptedLLM.calls() == []

    # 2. Pure tenant account pool route (no platform: true) without billing_account_id ->
    # passes billing gate and reaches SalixAgent.LLM / AccountPool dispatch (not :billing_unavailable).
    {:ok, pool_route} =
      SalixAgent.AccountPool.providers() |> hd() |> SalixAgent.AccountPool.route()

    tenant_pool_opts = Map.put(pool_route, "account_pool_tenant", valid_tenant)
    assert SalixAgent.LLMMetering.tenant_funded_route?(tenant_pool_opts)

    assert {:error, :model_failed} =
             GroupTriageFork.evaluate(
               request,
               identity,
               llm_resolver: fn _ -> {:ok, tenant_pool_opts} end
             )

    # 3. Pure tenant BYOK route (no platform: true) without billing_account_id -> allowed.
    byok_opts = %{"model" => "byok-model", "credential_scope" => "tenant"}
    assert SalixAgent.LLMMetering.tenant_funded_route?(byok_opts)

    assert {:ok, %{"kind" => "silence", "reason_code" => "no_useful_addition"}} =
             GroupTriageFork.evaluate(
               request,
               identity,
               llm_resolver: fn _ -> {:ok, byok_opts} end
             )

    assert length(ScriptedLLM.calls()) == 1
  end

  test "isolates EventArchive adapter exceptions so tool loop, decision, and egress succeed",
       %{identity: identity, billing_ctx: billing_ctx} do
    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, RaisingArchive)

    start_supervised!(
      {ScriptedLLM,
       [
         {:assistant, "", [%{id: "t1", name: "read_file", args: %{"path" => "/OPERATOR.md"}}]},
         {:final, ~s({"kind":"reply","text":"Archive outage does not block fork reply."})}
       ]}
    )

    assert {:ok, %{"kind" => "reply", "text" => "Archive outage does not block fork reply."}} =
             GroupTriageFork.evaluate(
               %{
                 "provider" => "slack",
                 "connect_id" => "con_1",
                 "chat_id" => "C0DEPLOYS",
                 "internal_chat?" => true,
                 "messages" => [%{"text" => "need help"}]
               },
               identity,
               billing_context: billing_ctx,
               router_loader: fn _ -> {:error, :not_found} end,
               llm_resolver: fn _ -> {:ok, %{}} end,
               file_backend: %{
                 read: fn _, "/OPERATOR.md" -> {:ok, "Role: ops", false} end,
                 list: fn _, _ -> ["/OPERATOR.md"] end
               }
             )

    res = GroupTriageFork.reserve_egress(identity)
    assert :ok = GroupTriageFork.record_egress(identity, %{"reply_text" => "ok"}, res)
  end

  test "preserves real anthropic_thinking provider_meta (without trace_meta) and signature fidelity through SalixLlm.Convert.to_anthropic",
       %{identity: identity, billing_ctx: billing_ctx} do
    model = "claude-sonnet-4-5"

    provider_meta = %{
      "anthropic_thinking" => [
        %{
          "type" => "thinking",
          "thinking" => "check operator file",
          "signature" => "sig_verified_123"
        }
      ],
      "anthropic_thinking_model" => model
    }

    trace_meta = %{"latency_ms" => 42, "provider_request_id" => "req_internal_only"}

    start_supervised!(
      {ScriptedLLM,
       [
         {:assistant, "Checking playbook.",
          [%{id: "toolu_1", name: "read_file", args: %{"path" => "/OPERATOR.md"}}], provider_meta,
          trace_meta},
         {:final, ~s({"kind":"silence","reason_code":"already_handled"})}
       ]}
    )

    assert {:ok, %{"kind" => "silence", "reason_code" => "already_handled"}} =
             GroupTriageFork.evaluate(
               %{
                 "provider" => "slack",
                 "connect_id" => "con_1",
                 "chat_id" => "C0DEPLOYS",
                 "internal_chat?" => true,
                 "messages" => [%{"text" => "already fixed"}]
               },
               identity,
               billing_context: billing_ctx,
               router_loader: fn _ -> {:error, :not_found} end,
               llm_resolver: fn _ -> {:ok, %{"model" => model}} end,
               file_backend: %{
                 read: fn _, "/OPERATOR.md" -> {:ok, "Role: ops", false} end,
                 list: fn _, _ -> ["/OPERATOR.md"] end
               }
             )

    [_first_call, second_call] = ScriptedLLM.calls()

    assistant_msg = Enum.find(second_call.messages, &(&1.role == "assistant"))
    assert assistant_msg.provider_meta == provider_meta
    refute Map.has_key?(assistant_msg, :trace_meta)

    assert [%{"id" => "toolu_1", "name" => "read_file", "args" => %{"path" => "/OPERATOR.md"}}] =
             assistant_msg.tool_calls

    {_system, anthropic_messages} = SalixLlm.Convert.to_anthropic(second_call.messages, model)

    assert Enum.any?(anthropic_messages, fn
             %{"role" => "assistant", "content" => blocks} when is_list(blocks) ->
               Enum.any?(
                 blocks,
                 &(&1["type"] == "thinking" and &1["signature"] == "sig_verified_123")
               ) and
                 Enum.any?(blocks, &(&1["type"] == "tool_use" and &1["id"] == "toolu_1"))

             _ ->
               false
           end)

    assert Enum.any?(anthropic_messages, fn
             %{"role" => "user", "content" => blocks} when is_list(blocks) ->
               Enum.any?(
                 blocks,
                 &(&1["type"] == "tool_result" and &1["tool_use_id"] == "toolu_1")
               )

             _ ->
               false
           end)
  end

  test "deterministically blocks write tools, unknown tools, /drive paths, path traversal, binary files, list_files > 200, and > 8 tool calls",
       %{identity: identity, billing_ctx: billing_ctx} do
    owner = SystemsRuntime.Proc.self()

    many_files =
      Enum.map(1..250, &"/memory/note_#{String.pad_leading(Integer.to_string(&1), 3, "0")}.md")

    file_backend = %{
      read: fn _ctx, path ->
        case path do
          "/memory/binary.bin" ->
            {:ok, <<0xFF, 0xFE, 0x00, 0x80>>, false}

          other ->
            SystemsRuntime.Proc.send(owner, {:unexpected_file_read, other})
            {:ok, "SHOULD NOT BE READ", false}
        end
      end,
      list: fn _ctx, _prefix -> many_files end
    }

    start_supervised!(
      {ScriptedLLM,
       [
         {:assistant, "",
          [
            %{id: "w1", name: "edit_file", args: %{"path" => "/OPERATOR.md", "content" => "x"}},
            %{
              id: "w2",
              name: "fs.write_file",
              args: %{"path" => "/memory/a.md", "content" => "x"}
            },
            %{id: "r1", name: "read_file", args: %{"path" => "/drive/secret.md"}},
            %{id: "r2", name: "read_file", args: %{"path" => "/memory/../drive/x"}},
            %{id: "r3", name: "read_file", args: %{"path" => "/etc/passwd"}},
            %{id: "b1", name: "read_file", args: %{"path" => "/memory/binary.bin"}},
            %{id: "l1", name: "list_files", args: %{"prefix" => "/memory"}},
            %{id: "r4", name: "read_file", args: %{"path" => "/drive/other.md"}},
            %{id: "c9", name: "list_files", args: %{"prefix" => ""}}
          ]},
         {:final, ~s({"kind":"silence","reason_code":"insufficient_evidence"})}
       ]}
    )

    assert {:ok, %{"kind" => "silence", "reason_code" => "insufficient_evidence"}} =
             GroupTriageFork.evaluate(
               %{"internal_chat?" => true, "messages" => [%{"text" => "hi"}]},
               identity,
               billing_context: billing_ctx,
               router_loader: fn _ -> {:error, :not_found} end,
               llm_resolver: fn _ -> {:ok, %{}} end,
               file_backend: file_backend
             )

    refute_received {:unexpected_file_read, _}

    [_first_call, second_call] = ScriptedLLM.calls()

    tool_results =
      second_call.messages
      |> Enum.filter(&(&1.role == "tool"))
      |> Map.new(fn m -> {m.tool_call_id, Jason.decode!(m.content)} end)

    assert tool_results["w1"] == %{"error" => "tool_not_allowed"}
    assert tool_results["w2"] == %{"error" => "tool_not_allowed"}
    assert tool_results["r1"] == %{"error" => "path_not_allowed"}
    assert tool_results["r2"] == %{"error" => "path_not_allowed"}
    assert tool_results["r3"] == %{"error" => "path_not_allowed"}
    assert tool_results["b1"] == %{"error" => "binary_file_not_supported"}
    assert tool_results["l1"]["ok"] == true
    assert length(tool_results["l1"]["files"]) == 200
    assert tool_results["c9"] == %{"error" => "too_many_tool_calls"}
  end

  test "external or mixed chat never loads Router history and never exposes or allows file tools",
       %{identity: identity, billing_ctx: billing_ctx} do
    owner = SystemsRuntime.Proc.self()

    start_supervised!(
      {ScriptedLLM,
       [
         {:assistant, "",
          [
            %{id: "e1", name: "read_file", args: %{"path" => "/OPERATOR.md"}},
            %{id: "e2", name: "list_files", args: %{"prefix" => "/memory"}},
            %{id: "e3", name: "read_chat_history", args: %{"limit" => 5}}
          ]},
         {:final, ~s({"kind":"silence","reason_code":"no_useful_addition"})}
       ]}
    )

    request = %{
      "provider" => "slack",
      "connect_id" => "con_1",
      "chat_id" => "C0EXT",
      "internal_chat?" => false,
      "messages" => [%{"text" => "hello from external partner"}],
      "read_chat_history" => fn limit -> [%{"text" => "public msg", "limit" => limit}] end
    }

    assert {:ok, %{"kind" => "silence", "reason_code" => "no_useful_addition"}} =
             GroupTriageFork.evaluate(
               request,
               identity,
               billing_context: billing_ctx,
               router_loader: fn _ ->
                 SystemsRuntime.Proc.send(owner, :router_loader_called)
                 {:ok, %{"agent_id" => @agent}, "ses_secret"}
               end,
               history_loader: fn _, _, _, _ ->
                 SystemsRuntime.Proc.send(owner, :history_loader_called)
                 {:ok, [%{"role" => "user", "text" => "INTERNAL SECRET"}]}
               end,
               llm_resolver: fn _ -> {:ok, %{}} end,
               file_backend: %{
                 read: fn _, _ ->
                   SystemsRuntime.Proc.send(owner, :file_read_called)
                   {:ok, "INTERNAL SECRET", false}
                 end,
                 list: fn _, _ ->
                   SystemsRuntime.Proc.send(owner, :file_list_called)
                   ["/OPERATOR.md"]
                 end
               }
             )

    refute_received :router_loader_called
    refute_received :history_loader_called
    refute_received :file_read_called
    refute_received :file_list_called

    [first_call, second_call] = ScriptedLLM.calls()
    assert Enum.map(first_call.tools, & &1["name"]) == ["read_chat_history"]

    [_, %{role: "user", content: user_json}] = first_call.messages
    payload = Jason.decode!(user_json)
    refute Map.has_key?(payload, "router_recent_history")
    refute user_json =~ "INTERNAL SECRET"

    tool_results =
      second_call.messages
      |> Enum.filter(&(&1.role == "tool"))
      |> Map.new(fn m -> {m.tool_call_id, Jason.decode!(m.content)} end)

    assert tool_results["e1"] == %{"error" => "tool_not_allowed"}
    assert tool_results["e2"] == %{"error" => "tool_not_allowed"}

    assert tool_results["e3"] == %{
             "ok" => true,
             "messages" => [%{"text" => "public msg", "limit" => 5}]
           }
  end

  test "returns {:error, :invalid_model_answer} when exceeding 5 steps or emitting invalid JSON",
       %{identity: identity, billing_ctx: billing_ctx} do
    tool_step = {:assistant, "", [%{id: "s", name: "list_files", args: %{"prefix" => ""}}]}

    start_supervised!({ScriptedLLM, List.duplicate(tool_step, 6)})

    assert {:error, :invalid_model_answer} =
             GroupTriageFork.evaluate(
               %{"internal_chat?" => true, "messages" => [%{"text" => "loop"}]},
               identity,
               billing_context: billing_ctx,
               router_loader: fn _ -> {:error, :not_found} end,
               llm_resolver: fn _ -> {:ok, %{}} end,
               file_backend: %{read: fn _, _ -> {:error, :not_found} end, list: fn _, _ -> [] end}
             )

    assert length(ScriptedLLM.calls()) == 5

    assert {:error, :invalid_model_answer} = GroupTriageFork.parse_decision("not json")
    assert {:error, :invalid_model_answer} = GroupTriageFork.parse_decision(~s({"kind":"wake"}))

    assert {:error, :invalid_model_answer} =
             GroupTriageFork.parse_decision(~s({"kind":"reply","text":"   "}))

    too_long = String.duplicate("a", 4_001)

    assert {:error, :invalid_model_answer} =
             GroupTriageFork.parse_decision(
               Jason.encode!(%{"kind" => "reply", "text" => too_long})
             )
  end

  test "internal chat accepts escalate decision and external chat deterministically rejects it",
       %{identity: identity, billing_ctx: billing_ctx} do
    start_supervised!(
      {ScriptedLLM,
       [
         {:final,
          ~s({"kind":"escalate","summary":"Unowned prod billing alert needs Router investigation and lead escalation."})},
         {:final, ~s({"kind":"escalate","summary":"Should be rejected in external chat"})}
       ]}
    )

    assert {:ok,
            %{
              "kind" => "escalate",
              "summary" =>
                "Unowned prod billing alert needs Router investigation and lead escalation."
            }} =
             GroupTriageFork.evaluate(
               %{
                 "provider" => "slack",
                 "connect_id" => "con_1",
                 "chat_id" => "C0OPS",
                 "internal_chat?" => true,
                 "messages" => [%{"message_id" => "200.1", "text" => "billing queue stuck"}]
               },
               identity,
               billing_context: billing_ctx,
               router_loader: fn _ -> {:error, :not_found} end,
               llm_resolver: fn _ -> {:ok, %{}} end,
               file_backend: %{read: fn _, _ -> {:error, :not_found} end, list: fn _, _ -> [] end}
             )

    assert {:error, :invalid_model_answer} =
             GroupTriageFork.evaluate(
               %{
                 "provider" => "slack",
                 "connect_id" => "con_1",
                 "chat_id" => "C0EXT",
                 "internal_chat?" => false,
                 "messages" => [%{"message_id" => "200.2", "text" => "external question"}]
               },
               identity,
               billing_context: billing_ctx,
               router_loader: fn _ -> {:error, :not_found} end,
               llm_resolver: fn _ -> {:ok, %{}} end
             )

    # Direct parse_decision/1 and parse_decision/2 boundary checks.
    escalate_json = ~s({"kind":"escalate","summary":"Need lead input on deploy window"})
    assert {:error, :invalid_model_answer} = GroupTriageFork.parse_decision(escalate_json)
    assert {:error, :invalid_model_answer} = GroupTriageFork.parse_decision(escalate_json, false)

    assert {:ok, %{"kind" => "escalate", "summary" => "Need lead input on deploy window"}} =
             GroupTriageFork.parse_decision(escalate_json, true)

    assert {:error, :invalid_model_answer} =
             GroupTriageFork.parse_decision(~s({"kind":"escalate","summary":"   "}), true)

    assert {:error, :invalid_model_answer} =
             GroupTriageFork.parse_decision(
               Jason.encode!(%{"kind" => "escalate", "summary" => String.duplicate("x", 1_001)}),
               true
             )

    assert {:error, :invalid_model_answer} =
             GroupTriageFork.parse_decision(
               ~s({"kind":"escalate","summary":"ok","extra":"nope"}),
               true
             )
  end
end
