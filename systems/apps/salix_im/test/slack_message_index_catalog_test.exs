defmodule SalixIM.SlackMessageIndexCatalogTest do
  @moduledoc """
  Slack operation listings follow where the group message index runs: where it
  is inactive (production), `slack.message_search` and `slack.semantic_search`
  are absent from the API list and the manual. Dispatch metadata keeps them, so
  a direct call still reaches the operation's own unavailable error.
  """
  use SystemsClock.Case, async: false

  alias SalixIM.Provider.{Manuals, OperationRegistry}
  alias SalixIM.Provider.Slack.MessageSearch
  alias SalixIM.TestSupport.BanditServer

  alias SalixStore.{
    AgentPGStore,
    CasRecord,
    Ids,
    Keys,
    Repo,
    SlackSearchCatalog,
    SlackSearchSources
  }

  @tool_context_key :salix_im_provider_tool_context
  @loop_refusal {:error, "channel not available for loop read"}

  defmodule ActiveReader do
    @moduledoc false
    def active?, do: true
  end

  defmodule InactiveReader do
    @moduledoc false
    def active?, do: false
  end

  @index_ops ~w(slack.message_search slack.semantic_search)

  setup do
    previous = SystemsRuntime.get_env(:salix_im, :slack_message_search_reader)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, previous),
        else: SystemsRuntime.delete_env(:salix_im, :slack_message_search_reader)
    end)
  end

  test "a reader without active?/0 counts as inactive" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, __MODULE__)

    for listed <- listings(), op <- @index_ops, do: refute(op in listed, op)
  end

  test "an inactive message index hides its operations from every Slack listing" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, InactiveReader)

    for listed <- listings(), op <- @index_ops, do: refute(op in listed, op)

    for op <- @index_ops,
        do: assert({:ok, %{"safety" => "read"}} = OperationRegistry.metadata("slack", op))

    assert "slack.search" in OperationRegistry.api_names("slack")
  end

  test "an active message index lists its operations" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, ActiveReader)

    for listed <- listings(), op <- @index_ops, do: assert(op in listed, op)

    assert {:ok, %{"safety" => "read"}} =
             OperationRegistry.metadata("slack", "slack.message_search")
  end

  test "slack.search, slack.message_search, and slack.semantic_search schemas expose limit alias" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, ActiveReader)
    entries = Map.new(OperationRegistry.manual_api_entries("slack"), &{&1["name"], &1})

    search_schema = entries["slack.search"]["input_schema"]
    assert search_schema["additionalProperties"] == false
    assert Map.has_key?(search_schema["properties"], "count")
    assert Map.has_key?(search_schema["properties"], "limit")
    assert search_schema["properties"]["limit"]["maximum"] == 50

    for op <- @index_ops do
      schema = entries[op]["input_schema"]
      assert schema["additionalProperties"] == false
      assert Map.has_key?(schema["properties"], "count")
      assert Map.has_key?(schema["properties"], "limit")
      assert schema["properties"]["limit"]["maximum"] == 20

      [_query_branch, cursor_branch] = schema["oneOf"]
      disallowed_with_cursor = Enum.flat_map(cursor_branch["not"]["anyOf"], & &1["required"])
      assert "limit" in disallowed_with_cursor
      assert "count" in disallowed_with_cursor
    end
  end

  defmodule CaptureMessageSearchReader do
    @moduledoc false
    def active?, do: true

    def candidates(_scope, _connects, request) do
      if pid = SystemsRuntime.get_env(:salix_im, :test_message_search_pid) do
        send(pid, {:captured_request, request})
      end

      {:ok, []}
    end

    def current_sources(_tenant_id, _candidates), do: {:ok, %{}}
    def excerpts(_scope, _page), do: {:ok, []}
  end

  test "MessageSearch accepts limit alias, rejects conflicts/nil/unknown/invalid cursor, and passes count to reader" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, CaptureMessageSearchReader)
    test_pid = self()
    SystemsRuntime.put_env(:salix_im, :test_message_search_pid, test_pid)

    tenant_id = "t-msg-search-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    group_id = "g-msg-search-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    scope = %{tenant_id: tenant_id, group_id: group_id, agent_id: "agt-msg-search"}

    assert :ok =
             SalixStore.SlackSearchCatalog.remember_connects([
               %{
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "connect_id" => "slack-c1",
                 "workspace_id" => "T1",
                 "active" => true
               }
             ])

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_im, :test_message_search_pid)

      SalixStore.Repo.query!(
        "DELETE FROM slack_semantic.search_connects WHERE tenant_id = $1",
        [tenant_id]
      )
    end)

    assert {:error, "pass either count or limit, not conflicting values"} =
             SalixIM.Provider.Slack.MessageSearch.search(scope, "", %{
               "query" => "deploy",
               "count" => 10,
               "limit" => 15
             })

    for bad <- [
          %{"query" => "deploy", "limit" => 25},
          %{"query" => "deploy", "limit" => nil},
          %{"query" => "deploy", "count" => nil},
          %{"query" => "deploy", "limit" => "7"}
        ] do
      assert {:error, err} = SalixIM.Provider.Slack.MessageSearch.search(scope, "", bad)
      assert err =~ "must be an integer between 1 and 20"
    end

    assert {:error, err_unknown} =
             SalixIM.Provider.Slack.MessageSearch.search(scope, "", %{
               "query" => "deploy",
               "foo" => "bar"
             })

    assert err_unknown =~ "unknown parameter(s): foo"
    assert err_unknown =~ "count (or limit)"

    for bad_cursor <- ["*", "not-a-uuid"] do
      assert {:error, err_cursor} =
               SalixIM.Provider.Slack.MessageSearch.search(scope, "", %{"cursor" => bad_cursor})

      assert err_cursor =~ "Invalid cursor"
      assert err_cursor =~ "next_cursor"
      refute err_cursor =~ "unavailable"
    end

    assert {:error, err_expired} =
             SalixIM.Provider.Slack.MessageSearch.search(scope, "", %{
               "cursor" => SystemsRuntime.Proc.uuid()
             })

    assert err_expired =~ "expired"

    # Non-default limit=7 and equal count=7/limit=7 execute through catalog and reach reader with count=7
    for {mode, params} <- [
          {"hybrid", %{"query" => "deploy", "limit" => 7}},
          {"semantic", %{"query" => "deploy", "limit" => 7}},
          {"hybrid", %{"query" => "deploy", "count" => 7, "limit" => 7}}
        ] do
      assert {:ok, %{"messages" => [], "next_cursor" => nil}} =
               SalixIM.Provider.Slack.MessageSearch.search(scope, "", params, mode)

      assert_received {:captured_request, req}
      assert req["count"] == 7
      assert req["mode"] == mode
      assert req["query"] == "deploy"
    end
  end

  defmodule RealSchemaIMProvider do
    @moduledoc false
    def list_connects(_agent_id), do: {:ok, [%{"connect_id" => "slack-1", "provider" => "slack"}]}
    def list_connects(agent_id, _ctx), do: list_connects(agent_id)
    def builtin_provider_manual("slack"), do: Manuals.manual("slack")
    def builtin_provider_manual(_other), do: {:error, :unsupported}
    def provider_manual("slack"), do: Manuals.manual("slack")
    def provider_manual("slack", _agent_id), do: Manuals.manual("slack")
    def provider_manual("slack", _agent_id, _ctx), do: Manuals.manual("slack")
    def provider_manual(_other), do: {:error, :unsupported}
    def provider_manual(other, _agent_id), do: provider_manual(other)
    def provider_manual(other, _agent_id, _ctx), do: provider_manual(other)
    def call_api(_agent_id, _provider, _api, _args), do: {:ok, %{"ok" => true}}
  end

  test "full tool dispatch schema validation admits limit alias and rejects unknown or out-of-range params" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, ActiveReader)
    prev_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, RealSchemaIMProvider)

    on_exit(fn ->
      if prev_provider,
        do: SystemsRuntime.put_env(:salix_agent, :im_provider_mod, prev_provider),
        else: SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
    end)

    tools =
      for name <- ~w(im_api.slack.search im_api.slack.message_search im_api.slack.semantic_search) do
        entry = SalixAgent.Tools.ImRouter.builtin_help_entry(name)
        assert is_map(entry), "expected builtin_help_entry for #{name}"
        entry
      end

    ctx =
      %{
        agent_id: "agt-schema-check",
        tenant_id: "t-schema-check",
        group_id: "g-schema-check",
        session_id: "s-schema-check",
        role: "router",
        runtime_kind: :internal,
        tool_disclosure: %{"tools" => tools}
      }
      |> SalixAgent.PolicyDecoder.with_ordinary_defaults()

    [
      search_ok,
      search_unknown,
      search_oob,
      search_null_limit,
      msg_ok,
      sem_ok,
      msg_unknown,
      msg_null_limit,
      msg_blank_query,
      msg_cursor_with_limit,
      msg_query_and_cursor,
      sem_blank_query,
      sem_cursor_with_limit,
      sem_query_and_cursor
    ] =
      SalixAgent.Tools.prepare_for_dispatch(
        [
          %{
            id: "c-search-ok",
            name: "im_api.slack.search",
            args: %{"connect_id" => "slack-1", "query" => "deploy", "limit" => 10}
          },
          %{
            id: "c-search-unknown",
            name: "im_api.slack.search",
            args: %{"connect_id" => "slack-1", "query" => "deploy", "foo" => "bar"}
          },
          %{
            id: "c-search-oob",
            name: "im_api.slack.search",
            args: %{"connect_id" => "slack-1", "query" => "deploy", "limit" => 51}
          },
          %{
            id: "c-search-null-limit",
            name: "im_api.slack.search",
            args: %{"connect_id" => "slack-1", "query" => "deploy", "limit" => nil}
          },
          %{
            id: "c-msg-ok",
            name: "im_api.slack.message_search",
            args: %{"query" => "deploy", "limit" => 10}
          },
          %{
            id: "c-sem-ok",
            name: "im_api.slack.semantic_search",
            args: %{"query" => "deploy", "limit" => 10}
          },
          %{
            id: "c-msg-unknown",
            name: "im_api.slack.message_search",
            args: %{"query" => "deploy", "foo" => "bar"}
          },
          %{
            id: "c-msg-null-limit",
            name: "im_api.slack.message_search",
            args: %{"query" => "deploy", "limit" => nil}
          },
          %{
            id: "c-msg-blank-query",
            name: "im_api.slack.message_search",
            args: %{"query" => " "}
          },
          %{
            id: "c-msg-cursor-limit",
            name: "im_api.slack.message_search",
            args: %{"cursor" => "abc", "limit" => 5}
          },
          %{
            id: "c-msg-query-cursor",
            name: "im_api.slack.message_search",
            args: %{"query" => "deploy", "cursor" => "abc"}
          },
          %{
            id: "c-sem-blank-query",
            name: "im_api.slack.semantic_search",
            args: %{"query" => " "}
          },
          %{
            id: "c-sem-cursor-limit",
            name: "im_api.slack.semantic_search",
            args: %{"cursor" => "abc", "limit" => 5}
          },
          %{
            id: "c-sem-query-cursor",
            name: "im_api.slack.semantic_search",
            args: %{"query" => "deploy", "cursor" => "abc"}
          }
        ],
        ctx
      )

    refute search_ok[:guidance_reason]
    assert search_unknown[:guidance_reason] == "invalid_params"
    assert search_unknown[:guidance_error] =~ "unknown params: foo"
    assert search_oob[:guidance_reason] == "invalid_params"
    assert search_oob[:guidance_error] =~ "limit must be <= 50"
    refute search_null_limit[:guidance_reason]
    refute msg_ok[:guidance_reason]
    refute sem_ok[:guidance_reason]
    assert msg_unknown[:guidance_reason] == "invalid_params"
    assert msg_unknown[:guidance_error] =~ "unknown params: foo"
    refute msg_null_limit[:guidance_reason]

    assert {:error, "limit must be an integer between 1 and 50"} =
             SalixIM.Provider.Slack.MessageRead.search(
               %{},
               %{"id" => "slack-1", "workspace_id" => "T1"},
               %{"query" => "deploy", "limit" => nil}
             )

    for invalid_one_of <- [
          msg_blank_query,
          msg_cursor_with_limit,
          msg_query_and_cursor,
          sem_blank_query,
          sem_cursor_with_limit,
          sem_query_and_cursor
        ] do
      assert invalid_one_of[:guidance_reason] == "invalid_params"
      assert invalid_one_of[:guidance_error] =~ "start a new search with non-empty query"
      assert invalid_one_of[:guidance_error] =~ "continue pagination with cursor alone"
    end
  end

  defp listings do
    [
      OperationRegistry.api_names("slack"),
      Enum.map(OperationRegistry.manual_api_entries("slack"), & &1["name"]),
      Manuals.api_names("slack")
    ]
  end

  defmodule LoopSlackLoopback do
    use Plug.Builder
    import Plug.Conn

    plug(Plug.Parsers, parsers: [:urlencoded])
    plug(:dispatch)

    defp dispatch(conn, _opts) do
      owner = SystemsRuntime.fetch_env!(:salix_im, :loop_msg_search_test_owner)
      SystemsRuntime.Proc.send(owner, {:slack_http, conn.request_path, conn.body_params})

      case SystemsRuntime.fetch_env!(:salix_im, :loop_msg_search_test_handler).(
             conn.request_path,
             conn.body_params
           ) do
        {status, body} when is_integer(status) and is_map(body) ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(body))

        {status, body} when is_integer(status) and is_binary(body) ->
          send_resp(conn, status, body)

        body ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(body))
      end
    end
  end

  defmodule LoopFakeTaskLoops do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskLoops

    @impl true
    def request_task_loop(_attrs), do: {:error, :loops_unavailable}

    @impl true
    def task_loops(group_id, conversation_ids) do
      case SystemsRuntime.get_env(:salix_im, :loop_msg_search_task_loops_handler) do
        fun when is_function(fun, 2) -> fun.(group_id, conversation_ids)
        _other -> {:ok, %{}}
      end
    end

    @impl true
    def end_task_loops(_group_id, _conversation_id, _reason), do: :ok

    @impl true
    def delete_task_loops(_group_id, _conversation_id), do: {:ok, 0}
  end

  defmodule LoopMessageSearchReader do
    @moduledoc false
    def active?, do: true

    def candidates(_scope, _connects, request) do
      owner = SystemsRuntime.fetch_env!(:salix_im, :loop_msg_search_test_owner)
      SystemsRuntime.Proc.send(owner, {:search_candidates, request})
      rows = SystemsRuntime.fetch_env!(:salix_im, :loop_msg_search_test_candidates)

      rows =
        case request["channel"] do
          "" -> rows
          ch -> Enum.filter(rows, &(&1["channel_id"] == ch))
        end

      {:ok, rows}
    end

    def current_sources(_tenant_id, candidates) do
      {:ok,
       Map.new(candidates, fn c ->
         {{c["workspace_id"], c["channel_id"], c["message_ts_us"]},
          %{
            deleted: false,
            message_identity: c["message_identity"],
            payload_identity: c["payload_identity"]
          }}
       end)}
    end

    def excerpts(_scope, page) do
      owner = SystemsRuntime.fetch_env!(:salix_im, :loop_msg_search_test_owner)
      SystemsRuntime.Proc.send(owner, {:search_excerpts, page})

      {:ok,
       Enum.map(page, fn c ->
         %{
           "build_id" => c["build_id"],
           "unit" => c["unit"],
           "channel_id" => c["channel_id"],
           "text" => "excerpt-#{c["channel_id"]}-#{c["message_ts_us"]}"
         }
       end)}
    end
  end

  defmodule LoopCrossToolMirror do
    @moduledoc false
    def record_batch(_rows), do: :ok
  end

  defmodule LoopCrossToolReader do
    @moduledoc false
    def search(_scope, _opts) do
      {:ok,
       %{
         messages: [
           %{
             "type" => "message",
             "channel" => "C0ALLOWED01",
             "ts" => "1795500020.000100",
             "user" => "U1",
             "text" => "deploy hit 1"
           }
         ],
         next_cursor: {1_795_500_020_000_100, "C0ALLOWED01"},
         has_more?: true
       }}
    end
  end

  describe "a Loop's MessageSearch (slack.message_search and slack.semantic_search)" do
    setup do
      keys =
        ~w(slack_api_base_url loop_msg_search_test_owner loop_msg_search_test_handler loop_msg_search_test_candidates task_loops_mod loop_msg_search_task_loops_handler)a

      previous = Map.new(keys, &{&1, SystemsRuntime.get_env(:salix_im, &1)})
      previous_context = Process.get(@tool_context_key)

      {:ok, _} = Application.ensure_all_started(:req)
      SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, LoopMessageSearchReader)
      SystemsRuntime.put_env(:salix_im, :loop_msg_search_test_owner, SystemsRuntime.Proc.self())
      SystemsRuntime.delete_env(:salix_im, :loop_msg_search_task_loops_handler)

      tenant = Ids.new_tenant_id()
      group = Ids.new_group_id(tenant)
      agent_id = Ids.new_agent_id(group)
      connect_id = Ids.new_connect_id()
      workspace_id = "T_LOOP_MS"

      {:ok, _} =
        CasRecord.create(Keys.ctl_group(group), %{
          "tenant_id" => tenant,
          "group_id" => group,
          "router_conversation_id" => Ids.new_conversation_id()
        })

      {:ok, _} =
        AgentPGStore.create(agent_id, to_string(node()), SalixAgent.State, %{
          "agent_id" => agent_id,
          "tenant_id" => tenant,
          "group_id" => group,
          "role" => "worker",
          "heartbeat_schedule_id" => Ids.new_schedule_id()
        })

      connect = %{
        "provider" => "slack",
        "tenant_id" => tenant,
        "group_id" => group,
        "connect_id" => connect_id,
        "connect_generation" => "gen-1",
        "workspace_id" => workspace_id,
        "app_id" => "A_LOOP_MS",
        "bot_token" => "xoxb-loop-ms",
        "oauth_completed_at" => 1
      }

      {:ok, _} = CasRecord.create(Keys.ctl_im_connect(group, connect_id), connect)
      :ok = SlackSearchCatalog.remember_connects([connect])

      channels = ~w(D0LOOPDM001 C0LEFT00001 G0MPIM00001 C0ALLOWED01)
      :ok = SlackSearchCatalog.remember_channels(connect, channels)

      base_ts = 1_795_500_000_000_000

      candidates =
        [
          {"D0LOOPDM001", base_ts + 50},
          {"C0LEFT00001", base_ts + 40},
          {"G0MPIM00001", base_ts + 30},
          {"C0ALLOWED01", base_ts + 20},
          {"C0ALLOWED01", base_ts + 10}
        ]
        |> Enum.with_index(1)
        |> Enum.map(fn {{ch, ts_us}, idx} ->
          build_id = SystemsRuntime.Proc.uuid()
          msg_id = "msg-#{idx}"
          payload_id = "pay-#{idx}"

          :ok =
            SlackSearchSources.admit!([
              %{
                "tenant_id" => tenant,
                "group_id" => group,
                "connect_id" => connect_id,
                "workspace_id" => workspace_id,
                "channel_id" => ch,
                "message_ts_us" => ts_us,
                "ingest_source" => "backfill"
              }
            ])

          Repo.query!(
            """
            INSERT INTO slack_semantic.search_components
              (tenant_id, group_id, connect_id, connect_generation, workspace_id, channel_id,
               message_ts_us, component, change_epoch, build_id, build_sequence,
               message_identity, payload_identity, unit_count, file_id, file_epoch, published_at)
            VALUES ($1,$2,$3,$4,$5,$6,$7,$8,1,$9::text::uuid,1,$10,$11,1,'',0,timezone('UTC', clock_timestamp()))
            """,
            [
              tenant,
              group,
              connect_id,
              "gen-1",
              workspace_id,
              ch,
              ts_us,
              "message_text",
              build_id,
              msg_id,
              payload_id
            ]
          )

          %{
            "tenant_id" => tenant,
            "group_id" => group,
            "connect_id" => connect_id,
            "connect_generation" => "gen-1",
            "workspace_id" => workspace_id,
            "channel_id" => ch,
            "message_ts_us" => ts_us,
            "component" => "message_text",
            "build_id" => build_id,
            "unit" => 0,
            "message_identity" => msg_id,
            "payload_identity" => payload_id
          }
        end)

      SystemsRuntime.put_env(:salix_im, :loop_msg_search_test_candidates, candidates)

      serve_loop_slack(fn "/api/conversations.info", %{"channel" => ch} ->
        case ch do
          "C0ALLOWED01" ->
            %{
              "ok" => true,
              "channel" => %{
                "id" => "C0ALLOWED01",
                "is_channel" => true,
                "is_member" => true,
                "is_archived" => false,
                "is_im" => false,
                "is_mpim" => false
              }
            }

          "C0LEFT00001" ->
            %{
              "ok" => true,
              "channel" => %{
                "id" => "C0LEFT00001",
                "is_channel" => true,
                "is_member" => false,
                "is_archived" => false,
                "is_im" => false,
                "is_mpim" => false
              }
            }

          "G0MPIM00001" ->
            %{
              "ok" => true,
              "channel" => %{
                "id" => "G0MPIM00001",
                "is_channel" => false,
                "is_group" => true,
                "is_member" => true,
                "is_archived" => false,
                "is_im" => false,
                "is_mpim" => true
              }
            }

          other ->
            %{"ok" => false, "error" => "channel_not_found", "channel" => other}
        end
      end)

      on_exit(fn ->
        Enum.each(previous, fn
          {key, nil} -> SystemsRuntime.delete_env(:salix_im, key)
          {key, value} -> SystemsRuntime.put_env(:salix_im, key, value)
        end)

        if previous_context,
          do: Process.put(@tool_context_key, previous_context),
          else: Process.delete(@tool_context_key)

        for table <-
              ~w(search_windows search_components search_sources search_channels search_connects) do
          Repo.query!("DELETE FROM slack_semantic.#{table} WHERE tenant_id = $1", [tenant])
        end
      end)

      %{
        scope: %{tenant_id: tenant, group_id: group, agent_id: agent_id},
        connect_id: connect_id,
        connect: connect
      }
    end

    test "refuses explicit DM or unjoined/mpim channel before candidate lookup or excerpts", %{
      scope: scope,
      connect_id: connect_id
    } do
      for context <- [
            %{"loop_id" => "lp1", "acting" => %{"kind" => "none"}},
            %{
              "loop_id" => "lp1",
              "acting" => %{
                "kind" => "person",
                "origin" => %{"provider" => "loop", "loop_id" => "lp1"}
              }
            },
            %{
              "acting" => %{
                "kind" => "person",
                "origin" => %{"provider" => "loop", "loop_id" => "lp1"}
              }
            }
          ],
          mode <- ["hybrid", "semantic"] do
        Process.put(@tool_context_key, context)

        # Explicit DM: refused with zero Slack HTTP and zero candidate index reads.
        assert @loop_refusal ==
                 MessageSearch.search(
                   scope,
                   connect_id,
                   %{"query" => "secret", "channel" => "D0LOOPDM001"},
                   mode
                 )

        refute_received {:slack_http, _, _}
        refute_received {:search_candidates, _}
        refute_received {:search_excerpts, _}

        # Explicit unjoined / mpim channel: refused before candidate lookup or excerpts.
        for bad_ch <- ["C0LEFT00001", "G0MPIM00001"] do
          assert @loop_refusal ==
                   MessageSearch.search(
                     scope,
                     connect_id,
                     %{"query" => "deploy", "channel" => bad_ch},
                     mode
                   )

          assert_received {:slack_http, "/api/conversations.info", %{"channel" => ^bad_ch}}
          refute_received {:search_candidates, _}
          refute_received {:search_excerpts, _}
        end
      end
    end

    test "allows explicit joined channel with single memoized conversations.info check", %{
      scope: scope,
      connect_id: connect_id
    } do
      Process.put(@tool_context_key, %{"loop_id" => "lp1", "acting" => %{"kind" => "none"}})

      assert {:ok, %{"messages" => msgs}} =
               MessageSearch.search(
                 scope,
                 connect_id,
                 %{"query" => "deploy", "channel" => "C0ALLOWED01", "count" => 5},
                 "hybrid"
               )

      assert length(msgs) == 2
      assert Enum.all?(msgs, &(&1["channel_id"] == "C0ALLOWED01"))
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
      refute_received {:slack_http, "/api/conversations.info", _}
    end

    test "explicit channel cursor continuation fails closed when bot leaves the channel mid-pagination",
         %{scope: scope, connect_id: connect_id} do
      Process.put(@tool_context_key, %{"loop_id" => "lp1", "acting" => %{"kind" => "none"}})

      assert {:ok, %{"messages" => [%{"channel_id" => "C0ALLOWED01"}], "next_cursor" => cursor}} =
               MessageSearch.search(
                 scope,
                 connect_id,
                 %{"query" => "deploy", "channel" => "C0ALLOWED01", "count" => 1},
                 "hybrid"
               )

      assert is_binary(cursor) and cursor != ""
      assert_received {:search_excerpts, [%{"channel_id" => "C0ALLOWED01"}]}
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
      refute_received {:slack_http, "/api/conversations.info", _}

      # Bot is removed from C0ALLOWED01 before page 2.
      serve_loop_slack(fn "/api/conversations.info", %{"channel" => "C0ALLOWED01"} ->
        %{
          "ok" => true,
          "channel" => %{
            "id" => "C0ALLOWED01",
            "is_channel" => true,
            "is_member" => false,
            "is_archived" => false,
            "is_im" => false,
            "is_mpim" => false
          }
        }
      end)

      assert @loop_refusal ==
               MessageSearch.search(scope, connect_id, %{"cursor" => cursor}, "hybrid")

      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
      refute_received {:search_excerpts, _}
    end

    test "cross-channel search checks channels lazily per page and bounds new checks to 10 per call",
         %{
           scope: scope,
           connect_id: connect_id,
           connect: connect
         } do
      Process.put(@tool_context_key, %{"loop_id" => "lp1", "acting" => %{"kind" => "none"}})

      tail_channels =
        for n <- 1..15 do
          "C0TAIL" <> String.pad_leading(Integer.to_string(n), 5, "0")
        end

      :ok = SlackSearchCatalog.remember_channels(connect, tail_channels)

      base_ts = 1_795_600_000_000_000

      existing_allowed =
        SystemsRuntime.fetch_env!(:salix_im, :loop_msg_search_test_candidates)
        |> Enum.find(&(&1["channel_id"] == "C0ALLOWED01"))

      tail_candidates =
        tail_channels
        |> Enum.with_index(1)
        |> Enum.map(fn {ch, idx} ->
          ts_us = base_ts - idx
          insert_loop_candidate(scope, connect, ch, ts_us, "tail-msg-#{idx}", "tail-pay-#{idx}")
        end)

      SystemsRuntime.put_env(
        :salix_im,
        :loop_msg_search_test_candidates,
        [existing_allowed | tail_candidates]
      )

      # Page 1 fills count=1 from C0ALLOWED01 and sends ZERO conversations.info for C0TAIL*.
      assert {:ok, %{"messages" => [%{"channel_id" => "C0ALLOWED01"}], "next_cursor" => cursor1}} =
               MessageSearch.search(
                 scope,
                 connect_id,
                 %{"query" => "deploy", "count" => 1},
                 "hybrid"
               )

      assert is_binary(cursor1) and cursor1 != ""
      assert_received {:search_excerpts, [%{"channel_id" => "C0ALLOWED01"}]}
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
      refute_received {:slack_http, "/api/conversations.info", _}

      # Page 2 scans at most 10 distinct unjoined tail channels and preserves the remaining 5 in cursor2.
      assert {:ok, %{"messages" => [], "next_cursor" => cursor2}} =
               MessageSearch.search(scope, connect_id, %{"cursor" => cursor1}, "hybrid")

      assert is_binary(cursor2) and cursor2 != ""
      assert_received {:search_excerpts, []}

      for n <- 1..10 do
        ch = "C0TAIL" <> String.pad_leading(Integer.to_string(n), 5, "0")
        assert_received {:slack_http, "/api/conversations.info", %{"channel" => ^ch}}
      end

      refute_received {:slack_http, "/api/conversations.info", _}

      # Page 3 drains the remaining 5 unjoined tail channels and closes the window.
      assert {:ok, %{"messages" => [], "next_cursor" => nil}} =
               MessageSearch.search(scope, connect_id, %{"cursor" => cursor2}, "hybrid")

      for n <- 11..15 do
        ch = "C0TAIL" <> String.pad_leading(Integer.to_string(n), 5, "0")
        assert_received {:slack_http, "/api/conversations.info", %{"channel" => ^ch}}
      end

      refute_received {:slack_http, "/api/conversations.info", _}
    end

    test "tail candidates strip D0LOOPDM002 before persisting window and filter mpim/unjoined on page 2",
         %{scope: scope, connect_id: connect_id, connect: connect} do
      Process.put(@tool_context_key, %{"loop_id" => "lp1", "acting" => %{"kind" => "none"}})
      :ok = SlackSearchCatalog.remember_channels(connect, ["D0LOOPDM002"])

      base_ts = 1_795_700_000_000_000

      tail_mix =
        [
          {"C0ALLOWED01", base_ts - 1},
          {"D0LOOPDM002", base_ts - 2},
          {"G0MPIM00001", base_ts - 3},
          {"C0LEFT00001", base_ts - 4},
          {"C0ALLOWED01", base_ts - 5}
        ]
        |> Enum.with_index(1)
        |> Enum.map(fn {{ch, ts_us}, idx} ->
          insert_loop_candidate(scope, connect, ch, ts_us, "mix-msg-#{idx}", "mix-pay-#{idx}")
        end)

      SystemsRuntime.put_env(:salix_im, :loop_msg_search_test_candidates, tail_mix)

      assert {:ok, %{"messages" => [first], "next_cursor" => cursor}} =
               MessageSearch.search(
                 scope,
                 connect_id,
                 %{"query" => "deploy", "count" => 1},
                 "hybrid"
               )

      assert first["channel_id"] == "C0ALLOWED01"
      assert is_binary(cursor) and cursor != ""
      assert_received {:search_excerpts, [%{"channel_id" => "C0ALLOWED01"}]}
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
      refute_received {:slack_http, "/api/conversations.info", _}

      # Persisted search_windows candidates must never contain D0LOOPDM002.
      [[persisted_candidates]] =
        Repo.query!(
          "SELECT candidates FROM slack_semantic.search_windows WHERE id = $1::text::uuid",
          [cursor]
        ).rows

      persisted_channels = Enum.map(persisted_candidates, & &1["channel_id"])
      refute "D0LOOPDM002" in persisted_channels
      assert persisted_channels == ["G0MPIM00001", "C0LEFT00001", "C0ALLOWED01"]

      # Page 2 filters out G0MPIM00001 and C0LEFT00001 before excerpts and returns the 2nd C0ALLOWED01 hit.
      assert {:ok, %{"messages" => [second], "next_cursor" => nil}} =
               MessageSearch.search(scope, connect_id, %{"cursor" => cursor}, "hybrid")

      assert second["channel_id"] == "C0ALLOWED01"
      assert second["text"] != first["text"]
      assert_received {:search_excerpts, [%{"channel_id" => "C0ALLOWED01"}]}
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "G0MPIM00001"}}
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0LEFT00001"}}
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
      refute_received {:slack_http, "/api/conversations.info", _}
    end

    test "transient Slack HTTP 429 and 503 return unavailable without overwriting search_windows and succeed after recovery",
         %{scope: scope, connect_id: connect_id} do
      Process.put(@tool_context_key, %{"loop_id" => "lp1", "acting" => %{"kind" => "none"}})

      # Page 1 succeeds and saves page 2's window.
      assert {:ok, %{"messages" => [first], "next_cursor" => cursor}} =
               MessageSearch.search(
                 scope,
                 connect_id,
                 %{"query" => "deploy", "count" => 1},
                 "hybrid"
               )

      assert first["channel_id"] == "C0ALLOWED01"
      assert is_binary(cursor) and cursor != ""
      assert_received {:search_candidates, _}
      assert_received {:search_excerpts, _}
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0LEFT00001"}}
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "G0MPIM00001"}}
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}

      [[window_count_before]] =
        Repo.query!(
          "SELECT count(*) FROM slack_semantic.search_windows WHERE tenant_id = $1",
          [scope.tenant_id]
        ).rows

      [[candidates_before]] =
        Repo.query!(
          "SELECT candidates FROM slack_semantic.search_windows WHERE id = $1::text::uuid",
          [cursor]
        ).rows

      # Slack returns transient 429 and 503 on page 2 continuation and explicit channel search.
      for response <- [
            {429, %{"ok" => false, "error" => "ratelimited"}},
            {503, "service unavailable"}
          ] do
        serve_loop_slack(fn "/api/conversations.info", _params -> response end)

        assert {:error,
                "Message search is unavailable; retry later or read channel/thread history."} ==
                 MessageSearch.search(scope, connect_id, %{"cursor" => cursor}, "hybrid")

        refute_received {:search_excerpts, _}
        assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}

        # Explicit channel search also fails unavailable on transient errors.
        assert {:error,
                "Message search is unavailable; retry later or read channel/thread history."} ==
                 MessageSearch.search(
                   scope,
                   connect_id,
                   %{"query" => "deploy", "channel" => "C0ALLOWED01"},
                   "hybrid"
                 )

        refute_received {:search_candidates, _}
        refute_received {:search_excerpts, _}
        assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}

        # search_windows was neither overwritten nor appended.
        [[window_count_after]] =
          Repo.query!(
            "SELECT count(*) FROM slack_semantic.search_windows WHERE tenant_id = $1",
            [scope.tenant_id]
          ).rows

        [[candidates_after]] =
          Repo.query!(
            "SELECT candidates FROM slack_semantic.search_windows WHERE id = $1::text::uuid",
            [cursor]
          ).rows

        assert window_count_after == window_count_before
        assert candidates_after == candidates_before
      end

      # After Slack recovers to 200, retrying the original cursor returns the 2nd C0ALLOWED01 hit.
      serve_loop_slack(fn "/api/conversations.info", %{"channel" => "C0ALLOWED01"} ->
        %{
          "ok" => true,
          "channel" => %{
            "id" => "C0ALLOWED01",
            "is_channel" => true,
            "is_member" => true,
            "is_archived" => false,
            "is_im" => false,
            "is_mpim" => false
          }
        }
      end)

      assert {:ok, %{"messages" => [second], "next_cursor" => nil}} =
               MessageSearch.search(scope, connect_id, %{"cursor" => cursor}, "hybrid")

      assert second["channel_id"] == "C0ALLOWED01"
      assert second["text"] != first["text"]
      assert_received {:search_excerpts, [%{"channel_id" => "C0ALLOWED01"}]}
    end

    test "MessageSearch enforces loop_context? for batched trusted_origins, source_message_ids, and sandbox TaskLoops, but not explicit human acting",
         %{scope: scope, connect_id: connect_id} do
      SystemsRuntime.put_env(:salix_im, :task_loops_mod, LoopFakeTaskLoops)

      SystemsRuntime.put_env(
        :salix_im,
        :loop_msg_search_task_loops_handler,
        fn
          gid, ["conv_loop_ms"] when gid == scope.group_id ->
            {:ok, %{"conv_loop_ms" => %{"loop_id" => "lp_sbx_ms"}}}

          _gid, _cids ->
            {:ok, %{}}
        end
      )

      for ctx <- [
            %{
              "acting" => %{"kind" => "none"},
              "trusted_origins" => [%{"provider" => "loop"}, %{"provider" => "internal"}]
            },
            %{
              "acting" => %{"kind" => "none"},
              "source_message_ids" => ["loop:lp1:d1"]
            },
            %{
              "group_id" => scope.group_id,
              "task_conversation_id" => "conv_loop_ms",
              "acting" => %{"kind" => "source", "origin" => %{"provider" => "station"}}
            }
          ] do
        Process.put(@tool_context_key, ctx)

        assert @loop_refusal ==
                 MessageSearch.search(
                   scope,
                   connect_id,
                   %{"query" => "secret", "channel" => "D0LOOPDM001"},
                   "hybrid"
                 )

        refute_received {:slack_http, _, _}
        refute_received {:search_candidates, _}
      end

      # Explicit human acting in a mixed CMFT Router batch is not blocked.
      Process.put(@tool_context_key, %{
        "group_id" => scope.group_id,
        "task_conversation_id" => "conv_normal_ms",
        "acting" => %{
          "kind" => "person",
          "origin" => %{"provider" => "slack", "user_id" => "U_HUMAN"}
        },
        "trusted_origins" => [%{"provider" => "loop"}, %{"provider" => "slack"}],
        "source_message_ids" => ["loop:lp1:d1", "slack:m1"]
      })

      assert {:ok, %{"messages" => msgs}} =
               MessageSearch.search(
                 scope,
                 connect_id,
                 %{"query" => "deploy", "channel" => "D0LOOPDM001"},
                 "hybrid"
               )

      assert Enum.map(msgs, & &1["channel_id"]) == ["D0LOOPDM001"]
      refute_received {:slack_http, _, _}
    end

    test "cross-channel search filters out DM, unjoined, and mpim before excerpts and pagination window",
         %{scope: scope, connect_id: connect_id} do
      Process.put(@tool_context_key, %{
        "loop_id" => "lp1",
        "acting" => %{
          "kind" => "person",
          "origin" => %{"provider" => "loop", "loop_id" => "lp1"}
        }
      })

      for mode <- ["hybrid", "semantic"] do
        assert {:ok, %{"messages" => [first], "next_cursor" => cursor}} =
                 MessageSearch.search(
                   scope,
                   connect_id,
                   %{"query" => "deploy", "count" => 1},
                   mode
                 )

        assert first["channel_id"] == "C0ALLOWED01"
        assert is_binary(cursor) and cursor != ""

        # Only C0ALLOWED01 reached reader.excerpts; DMs never hit conversations.info; C0ALLOWED01 checked once.
        assert_received {:search_excerpts, [ex_row]}
        assert ex_row["channel_id"] == "C0ALLOWED01"
        assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0LEFT00001"}}
        assert_received {:slack_http, "/api/conversations.info", %{"channel" => "G0MPIM00001"}}
        assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
        refute_received {:slack_http, "/api/conversations.info", _}

        # Page 2 from the saved window returns only the remaining C0ALLOWED01 hit.
        assert {:ok, %{"messages" => [second], "next_cursor" => nil}} =
                 MessageSearch.search(scope, connect_id, %{"cursor" => cursor}, mode)

        assert second["channel_id"] == "C0ALLOWED01"
        assert second["text"] != first["text"]
        assert_received {:search_excerpts, [ex_row2]}
        assert ex_row2["channel_id"] == "C0ALLOWED01"
        assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
        refute_received {:slack_http, "/api/conversations.info", _}
      end
    end

    test "explicit channel matching more than 10 connects returns loop-specific over-budget error",
         %{scope: scope} do
      Process.put(@tool_context_key, %{"loop_id" => "lp1", "acting" => %{"kind" => "none"}})

      extra_connects =
        for idx <- 1..11 do
          %{
            "tenant_id" => scope.tenant_id,
            "group_id" => scope.group_id,
            "connect_id" => "con-loop-budget-#{idx}",
            "workspace_id" => "T_LOOP_BUDGET_#{idx}",
            "active" => true
          }
        end

      :ok = SlackSearchCatalog.remember_connects(extra_connects)

      assert {:error,
              "Background Loop message search with an explicit channel covers at most 10 connects per request; select a connect or workspace."} ==
               MessageSearch.search(
                 scope,
                 "",
                 %{"query" => "deploy", "channel" => "C0ALLOWED01"},
                 "hybrid"
               )

      refute_received {:slack_http, _, _}
      refute_received {:search_candidates, _}
      refute_received {:search_excerpts, _}
    end

    test "passing a slack.search Loop UUID cursor to MessageSearch returns Invalid cursor instead of unavailable",
         %{scope: scope, connect_id: connect_id, connect: connect} do
      prev_mirror = SystemsRuntime.get_env(:salix_im, :slack_message_mirror_mod)
      prev_reader = SystemsRuntime.get_env(:salix_im, :slack_message_mirror_reader_mod)

      on_exit(fn ->
        if prev_mirror,
          do: SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, prev_mirror),
          else: SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_mod)

        if prev_reader,
          do: SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, prev_reader),
          else: SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_reader_mod)
      end)

      SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, LoopCrossToolMirror)
      SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, LoopCrossToolReader)

      Process.put(@tool_context_key, %{
        "loop_id" => "lp1",
        "group_id" => scope.group_id,
        "acting" => %{"kind" => "none"}
      })

      assert {:ok, %{"response_metadata" => %{"next_cursor" => loop_cursor}}} =
               SalixIM.Provider.Slack.MessageRead.search(
                 %{},
                 Map.put(connect, "workspace_url", "https://loop.slack.com"),
                 %{
                   "query" => "deploy",
                   "count" => 1
                 }
               )

      assert {:ok, _uuid} = Ecto.UUID.cast(loop_cursor)
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}

      for ctx <- [
            %{"loop_id" => "lp1", "group_id" => scope.group_id, "acting" => %{"kind" => "none"}},
            %{"agent_id" => scope.agent_id}
          ] do
        Process.put(@tool_context_key, ctx)

        assert {:error, err} =
                 MessageSearch.search(scope, connect_id, %{"cursor" => loop_cursor}, "hybrid")

        assert err =~ "Invalid cursor"
        refute err =~ "unavailable"
        refute_received {:slack_http, _, _}
        refute_received {:search_excerpts, _}
      end
    end

    test "non-Loop MessageSearch is unaffected and does not call conversations.info", %{
      scope: scope,
      connect_id: connect_id
    } do
      Process.put(@tool_context_key, %{"agent_id" => scope.agent_id})

      assert {:ok, %{"messages" => msgs}} =
               MessageSearch.search(
                 scope,
                 connect_id,
                 %{"query" => "deploy", "count" => 10},
                 "hybrid"
               )

      channels = Enum.map(msgs, & &1["channel_id"])
      assert "D0LOOPDM001" in channels
      assert "C0LEFT00001" in channels
      assert "C0ALLOWED01" in channels
      refute_received {:slack_http, _, _}
    end
  end

  defp insert_loop_candidate(scope, connect, ch, ts_us, msg_id, payload_id) do
    build_id = SystemsRuntime.Proc.uuid()

    :ok =
      SlackSearchSources.admit!([
        %{
          "tenant_id" => scope.tenant_id,
          "group_id" => scope.group_id,
          "connect_id" => connect["connect_id"],
          "workspace_id" => connect["workspace_id"],
          "channel_id" => ch,
          "message_ts_us" => ts_us,
          "ingest_source" => "backfill"
        }
      ])

    Repo.query!(
      """
      INSERT INTO slack_semantic.search_components
        (tenant_id, group_id, connect_id, connect_generation, workspace_id, channel_id,
         message_ts_us, component, change_epoch, build_id, build_sequence,
         message_identity, payload_identity, unit_count, file_id, file_epoch, published_at)
      VALUES ($1,$2,$3,$4,$5,$6,$7,$8,1,$9::text::uuid,1,$10,$11,1,'',0,timezone('UTC', clock_timestamp()))
      """,
      [
        scope.tenant_id,
        scope.group_id,
        connect["connect_id"],
        connect["connect_generation"],
        connect["workspace_id"],
        ch,
        ts_us,
        "message_text",
        build_id,
        msg_id,
        payload_id
      ]
    )

    %{
      "tenant_id" => scope.tenant_id,
      "group_id" => scope.group_id,
      "connect_id" => connect["connect_id"],
      "connect_generation" => connect["connect_generation"],
      "workspace_id" => connect["workspace_id"],
      "channel_id" => ch,
      "message_ts_us" => ts_us,
      "component" => "message_text",
      "build_id" => build_id,
      "unit" => 0,
      "message_identity" => msg_id,
      "payload_identity" => payload_id
    }
  end

  defp serve_loop_slack(handler) when is_function(handler, 2) do
    SystemsRuntime.put_env(:salix_im, :loop_msg_search_test_handler, handler)
    port = BanditServer.start_plug!(LoopSlackLoopback)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")
  end
end
