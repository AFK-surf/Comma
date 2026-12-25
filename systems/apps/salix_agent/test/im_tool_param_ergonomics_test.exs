defmodule SalixAgent.ImToolParamErgonomicsTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{SessionToolDispatch, ToolDisclosure, Tools}
  alias SalixAgent.Tools.ImRouter

  defmodule RecordingIMProvider do
    @behaviour SalixAgent.Tools.ImRouter

    @impl true
    def list_connects(agent_id), do: list_connects(agent_id, %{})

    @impl true
    def list_connects(_agent_id, context) do
      if pid = SystemsRuntime.get_env(:salix_agent, :im_ergo_counter_pid) do
        send(pid, {:im_list_connects, 2})
      end

      case SystemsRuntime.get_env(:salix_agent, :im_ergo_test_connects) do
        fun when is_function(fun, 1) ->
          {:ok, fun.(context)}

        connects when is_list(connects) ->
          {:ok, connects}

        _default ->
          {:ok,
           [
             %{"connect_id" => "internal", "provider" => "internal"},
             %{"connect_id" => "slack-1", "provider" => "slack"}
           ]}
      end
    end

    @impl true
    def provider_manual(provider, _agent_id, _context) do
      if pid = SystemsRuntime.get_env(:salix_agent, :im_ergo_counter_pid) do
        send(pid, {:im_provider_manual, 3, provider})
      end

      provider_manual(provider)
    end

    @impl true
    def provider_manual("internal") do
      {:ok,
       %{
         "provider" => "internal",
         "apis" => [
           %{
             "name" => "internal.send_message",
             "safety" => "write",
             "required_params" => ["conversation_id", "content"],
             "parameters" => %{
               "conversation_id" => "Target conversation ID.",
               "content" => "Message text."
             }
           }
         ]
       }}
    end

    def provider_manual("slack") do
      {:ok,
       %{
         "provider" => "slack",
         "apis" => [
           %{
             "name" => "slack.get_thread_replies",
             "safety" => "read",
             "required_params" => ["channel", "ts"],
             "parameters" => %{
               "channel" => "Slack channel ID.",
               "ts" => "Root thread timestamp."
             }
           },
           %{
             "name" => "slack.get_channel_history",
             "safety" => "read",
             "required_params" => ["channel"],
             "parameters" => %{
               "channel" => "Slack channel ID.",
               "limit" => "Maximum messages."
             }
           },
           %{
             "name" => "slack.get_user_info",
             "safety" => "read",
             "required_params" => ["user_id"],
             "parameters" => %{
               "user_id" => "Slack user ID."
             }
           },
           %{
             "name" => "slack.post_channel_message",
             "safety" => "write",
             "required_params" => ["channel", "text"],
             "parameters" => %{
               "channel" => "Slack channel ID.",
               "text" => "Message text."
             }
           },
           %{
             "name" => "slack.reply_message",
             "safety" => "write",
             "required_params" => ["channel", "thread_ts", "text"],
             "parameters" => %{
               "channel" => "Slack channel ID.",
               "thread_ts" => "Thread timestamp.",
               "text" => "Reply text."
             }
           },
           %{
             "name" => "slack.unknown_safety_op",
             "required_params" => ["channel"],
             "parameters" => %{
               "channel" => "Slack channel ID."
             }
           },
           %{
             "name" => "slack.group_search",
             "safety" => "read",
             "connect_required" => false,
             "required_params" => ["query"],
             "parameters" => %{
               "query" => "Search query."
             }
           }
         ]
       }}
    end

    def provider_manual(_provider), do: {:error, :unsupported}

    @impl true
    def call_api(_agent_id, provider, api, args) do
      if pid = SystemsRuntime.get_env(:salix_agent, :im_ergo_test_pid) do
        send(pid, {:im_call, provider, api, args})
      end

      {:ok, %{"ok" => true}}
    end
  end

  setup do
    prev_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    prev_pid = SystemsRuntime.get_env(:salix_agent, :im_ergo_test_pid)
    prev_connects = SystemsRuntime.get_env(:salix_agent, :im_ergo_test_connects)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, RecordingIMProvider)
    SystemsRuntime.put_env(:salix_agent, :im_ergo_test_pid, self())
    SystemsRuntime.delete_env(:salix_agent, :im_ergo_test_connects)

    on_exit(fn ->
      restore_env(:im_provider_mod, prev_provider)
      restore_env(:im_ergo_test_pid, prev_pid)
      restore_env(:im_ergo_test_connects, prev_connects)
    end)

    ctx =
      %{
        agent_id: "agt-ergo",
        tenant_id: "t-ergo",
        group_id: "g-ergo",
        session_id: "s-ergo",
        role: "router",
        runtime_kind: :internal,
        visible_reply_guard: :clean,
        visible_reply_phase: :clean
      }
      |> SalixAgent.TestSupport.with_plugin_projection()

    ctx = Map.put(ctx, :tool_disclosure, ToolDisclosure.materialize("router", :internal, ctx))
    %{ctx: ctx}
  end

  test "im_api.internal.* defaults missing or nil connect_id to internal and rejects explicit invalid values",
       %{ctx: ctx} do
    for args <- [
          %{"conversation_id" => "cnv1_1", "content" => "omitted"},
          %{"connect_id" => nil, "conversation_id" => "cnv1_1", "content" => "nil-string-key"},
          %{:connect_id => nil, "conversation_id" => "cnv1_1", "content" => "nil-atom-key"}
        ] do
      assert [%{error: false, content: content}] =
               SessionToolDispatch.execute(
                 [%{id: "c-ok", name: "im_api.internal.send_message", args: args}],
                 ctx
               )

      assert %{"ok" => true} = Jason.decode!(content)

      assert_received {:im_call, "internal", "internal.send_message",
                       %{"connect_id" => "internal", "params" => %{"conversation_id" => "cnv1_1"}}}
    end

    # Explicit non-nil connect_id values must never be overwritten.
    assert [%{error: false, status: "guidance", content: empty_content}] =
             SessionToolDispatch.execute(
               [
                 %{
                   id: "c-empty",
                   name: "im_api.internal.send_message",
                   args: %{
                     "connect_id" => "",
                     "conversation_id" => "cnv1_1",
                     "content" => "empty"
                   }
                 }
               ],
               ctx
             )

    assert %{"status" => "guidance", "guidance_reason" => "invalid_params"} =
             Jason.decode!(empty_content)

    assert [%{error: false, status: "guidance", content: int_content}] =
             SessionToolDispatch.execute(
               [
                 %{
                   id: "c-int",
                   name: "im_api.internal.send_message",
                   args: %{
                     "connect_id" => 123,
                     "conversation_id" => "cnv1_1",
                     "content" => "int"
                   }
                 }
               ],
               ctx
             )

    assert %{"status" => "guidance", "guidance_reason" => "invalid_params"} =
             Jason.decode!(int_content)

    assert [%{error: false, status: "guidance", content: bool_content}] =
             SessionToolDispatch.execute(
               [
                 %{
                   id: "c-bool",
                   name: "im_api.internal.send_message",
                   args: %{
                     "connect_id" => false,
                     "conversation_id" => "cnv1_1",
                     "content" => "bool"
                   }
                 }
               ],
               ctx
             )

    assert %{"status" => "guidance", "guidance_reason" => "invalid_params"} =
             Jason.decode!(bool_content)

    assert [%{error: true, content: other_content}] =
             SessionToolDispatch.execute(
               [
                 %{
                   id: "c-other",
                   name: "im_api.internal.send_message",
                   args: %{
                     "connect_id" => "other",
                     "conversation_id" => "cnv1_1",
                     "content" => "other"
                   }
                 }
               ],
               ctx
             )

    assert other_content =~ "connect not found"
    refute_received {:im_call, _, _, _}
  end

  test "im_api.slack.get_thread_replies accepts thread_ts alias and preserves explicit ts or invalid thread_ts",
       %{ctx: ctx} do
    for args <- [
          %{"connect_id" => "slack-1", "channel" => "C123", "thread_ts" => "1700000000.000100"},
          %{
            "connect_id" => "slack-1",
            "channel" => "C123",
            "ts" => nil,
            "thread_ts" => "1700000000.000100"
          }
        ] do
      assert [%{error: false, content: content}] =
               SessionToolDispatch.execute(
                 [%{id: "s-ok", name: "im_api.slack.get_thread_replies", args: args}],
                 ctx
               )

      assert %{"ok" => true} = Jason.decode!(content)

      assert_received {:im_call, "slack", "slack.get_thread_replies",
                       %{"connect_id" => "slack-1", "params" => params}}

      assert params == %{"channel" => "C123", "ts" => "1700000000.000100"}
    end

    # Existing non-nil ts is never overwritten even when thread_ts is also passed.
    assert [%{error: false, content: explicit_ts_content}] =
             SessionToolDispatch.execute(
               [
                 %{
                   id: "s-explicit-ts",
                   name: "im_api.slack.get_thread_replies",
                   args: %{
                     "connect_id" => "slack-1",
                     "channel" => "C123",
                     "ts" => "1700000000.000200",
                     "thread_ts" => "1700000000.000100"
                   }
                 }
               ],
               ctx
             )

    assert %{"ok" => true} = Jason.decode!(explicit_ts_content)

    assert_received {:im_call, "slack", "slack.get_thread_replies",
                     %{
                       "connect_id" => "slack-1",
                       "params" => %{
                         "channel" => "C123",
                         "ts" => "1700000000.000200",
                         "thread_ts" => "1700000000.000100"
                       }
                     }}

    # Empty, blank, or non-string thread_ts is not rewritten and is rejected.
    for invalid_args <- [
          %{"connect_id" => "slack-1", "channel" => "C123", "thread_ts" => ""},
          %{"connect_id" => "slack-1", "channel" => "C123", "thread_ts" => "   "},
          %{"connect_id" => "slack-1", "channel" => "C123", "thread_ts" => 123}
        ] do
      assert [%{error: false, status: "guidance", content: content}] =
               SessionToolDispatch.execute(
                 [%{id: "s-bad", name: "im_api.slack.get_thread_replies", args: invalid_args}],
                 ctx
               )

      assert %{"status" => "guidance", "guidance_reason" => "invalid_params"} =
               Jason.decode!(content)
    end

    assert %{"ts" => "1700000000.000200", "thread_ts" => "1700000000.000100"} =
             Tools.normalize_tool_params("im_api.slack.get_thread_replies", %{
               "ts" => "1700000000.000200",
               "thread_ts" => "1700000000.000100"
             })

    refute_received {:im_call, _, _, _}
  end

  test "Slack channel reads accept channel_id as channel, and still reject a missing channel and write aliases",
       %{ctx: ctx} do
    for {tool, args, params} <- [
          {"get_channel_history", %{"channel_id" => "C123", "limit" => 5},
           %{"channel" => "C123", "limit" => 5}},
          {"get_thread_replies", %{"channel_id" => "C123", "ts" => "1700.1"},
           %{"channel" => "C123", "ts" => "1700.1"}},
          # An explicit channel wins and the extra key stays for validation to see.
          {"get_channel_history", %{"channel" => "C999", "channel_id" => "C123"},
           %{"channel" => "C999", "channel_id" => "C123"}}
        ] do
      assert [%{error: false, content: content}] =
               SessionToolDispatch.execute(
                 [
                   %{
                     id: "ch-ok",
                     name: "im_api.slack.#{tool}",
                     args: Map.put(args, "connect_id", "slack-1")
                   }
                 ],
                 ctx
               )

      assert %{"ok" => true} = Jason.decode!(content)
      api = "slack.#{tool}"
      assert_received {:im_call, "slack", ^api, %{"params" => ^params}}
    end

    for {tool, args} <- [
          {"get_channel_history", %{"limit" => 5}},
          {"get_channel_history", %{"channel_id" => "  "}},
          {"post_channel_message", %{"channel_id" => "C123", "text" => "hi"}}
        ] do
      assert [%{error: false, status: "guidance", content: content}] =
               SessionToolDispatch.execute(
                 [
                   %{
                     id: "ch-bad",
                     name: "im_api.slack.#{tool}",
                     args: Map.put(args, "connect_id", "slack-1")
                   }
                 ],
                 ctx
               )

      assert %{"guidance_reason" => "invalid_params"} = Jason.decode!(content)
    end

    refute_received {:im_call, _, _, _}
  end

  test "ImRouter.call_dynamic_operation normalizes direct calls consistently", %{ctx: ctx} do
    assert {internal_json, _events} =
             ImRouter.call_dynamic_operation(
               "im_api.internal.send_message",
               %{"conversation_id" => "cnv1_direct", "content" => "hello"},
               ctx
             )

    assert %{"ok" => true} = Jason.decode!(internal_json)

    assert_received {:im_call, "internal", "internal.send_message",
                     %{
                       "connect_id" => "internal",
                       "params" => %{"conversation_id" => "cnv1_direct", "content" => "hello"}
                     }}

    assert slack_json =
             ImRouter.call_dynamic_operation(
               "im_api.slack.get_thread_replies",
               %{"connect_id" => "slack-1", "channel" => "C123", "thread_ts" => "1700.9"},
               ctx
             )

    assert %{"ok" => true} = Jason.decode!(slack_json)

    assert_received {:im_call, "slack", "slack.get_thread_replies",
                     %{
                       "connect_id" => "slack-1",
                       "params" => %{"channel" => "C123", "ts" => "1700.9"}
                     }}
  end

  test "im_api.slack.get_user_info accepts user alias, preserves explicit user_id, and rejects empty user_id or invalid user",
       %{ctx: ctx} do
    for args <- [
          %{"connect_id" => "slack-1", "user" => "U123"},
          %{"connect_id" => "slack-1", "user_id" => nil, "user" => "U123"},
          %{"connect_id" => "slack-1", :user => "U123"}
        ] do
      [prepared] =
        Tools.prepare_for_dispatch(
          [%{id: "u-prep", name: "im_api.slack.get_user_info", args: args}],
          ctx
        )

      refute prepared[:guidance_reason]
      assert prepared[:args] == %{"connect_id" => "slack-1", "user_id" => "U123"}

      assert [%{error: false, content: content}] =
               SessionToolDispatch.execute(
                 [%{id: "u-ok", name: "im_api.slack.get_user_info", args: args}],
                 ctx
               )

      assert %{"ok" => true} = Jason.decode!(content)

      assert_received {:im_call, "slack", "slack.get_user_info",
                       %{"connect_id" => "slack-1", "params" => %{"user_id" => "U123"}}}
    end

    assert direct_json =
             ImRouter.call_dynamic_operation(
               "im_api.slack.get_user_info",
               %{"connect_id" => "slack-1", "user" => "U456"},
               ctx
             )

    assert %{"ok" => true} = Jason.decode!(direct_json)

    assert_received {:im_call, "slack", "slack.get_user_info",
                     %{"connect_id" => "slack-1", "params" => %{"user_id" => "U456"}}}

    # Explicit non-nil user_id takes precedence over user alias.
    assert [%{error: false, content: explicit_content}] =
             SessionToolDispatch.execute(
               [
                 %{
                   id: "u-explicit",
                   name: "im_api.slack.get_user_info",
                   args: %{
                     "connect_id" => "slack-1",
                     "user_id" => "U999",
                     "user" => "U123"
                   }
                 }
               ],
               ctx
             )

    assert %{"ok" => true} = Jason.decode!(explicit_content)

    assert_received {:im_call, "slack", "slack.get_user_info",
                     %{
                       "connect_id" => "slack-1",
                       "params" => %{"user_id" => "U999", "user" => "U123"}
                     }}

    # Explicit non-nil user_id (including non-string) is preserved unchanged without user alias rewrite.
    assert %{"connect_id" => "slack-1", "user_id" => 123, "user" => "U123"} ==
             Tools.normalize_tool_params("im_api.slack.get_user_info", %{
               "connect_id" => "slack-1",
               "user_id" => 123,
               "user" => "U123"
             })

    # Explicit empty user_id or empty/blank/non-string user alias fail closed.
    for invalid_args <- [
          %{"connect_id" => "slack-1", "user_id" => "", "user" => "U123"},
          %{"connect_id" => "slack-1", "user" => ""},
          %{"connect_id" => "slack-1", "user" => "   "},
          %{"connect_id" => "slack-1", "user" => 123}
        ] do
      assert [%{error: false, status: "guidance", content: content}] =
               SessionToolDispatch.execute(
                 [%{id: "u-bad", name: "im_api.slack.get_user_info", args: invalid_args}],
                 ctx
               )

      assert %{"status" => "guidance", "guidance_reason" => "invalid_params"} =
               Jason.decode!(content)
    end

    refute_received {:im_call, _, _, _}
  end

  test "single visible connect read ops infer connect_id including with param aliases and fail closed otherwise",
       %{ctx: ctx} do
    # Combined omission of connect_id + parameter alias succeeds for read operations.
    assert [%{error: false, content: replies_content}] =
             SessionToolDispatch.execute(
               [
                 %{
                   id: "r-replies",
                   name: "im_api.slack.get_thread_replies",
                   args: %{"channel" => "C123", "thread_ts" => "1700.1"}
                 }
               ],
               ctx
             )

    assert %{"ok" => true} = Jason.decode!(replies_content)

    assert_received {:im_call, "slack", "slack.get_thread_replies",
                     %{
                       "connect_id" => "slack-1",
                       "params" => %{"channel" => "C123", "ts" => "1700.1"}
                     }}

    assert [%{error: false, content: user_content}] =
             SessionToolDispatch.execute(
               [
                 %{
                   id: "r-user",
                   name: "im_api.slack.get_user_info",
                   args: %{"user" => "U777"}
                 }
               ],
               ctx
             )

    assert %{"ok" => true} = Jason.decode!(user_content)

    assert_received {:im_call, "slack", "slack.get_user_info",
                     %{"connect_id" => "slack-1", "params" => %{"user_id" => "U777"}}}

    assert direct_json =
             ImRouter.call_dynamic_operation(
               "im_api.slack.get_user_info",
               %{"user" => "U888"},
               ctx
             )

    assert %{"ok" => true} = Jason.decode!(direct_json)

    assert_received {:im_call, "slack", "slack.get_user_info",
                     %{"connect_id" => "slack-1", "params" => %{"user_id" => "U888"}}}

    # Write operations and unknown-safety operations never infer connect_id even with 1 connect.
    for {op, args} <- [
          {"im_api.slack.post_channel_message", %{"channel" => "C123", "text" => "hi"}},
          {"im_api.slack.reply_message",
           %{"channel" => "C123", "thread_ts" => "1700.1", "text" => "hi"}},
          {"im_api.slack.unknown_safety_op", %{"channel" => "C123"}}
        ] do
      assert [%{error: false, status: "guidance", content: content}] =
               SessionToolDispatch.execute([%{id: "w-no-cid", name: op, args: args}], ctx)

      assert %{"status" => "guidance", "guidance_reason" => "invalid_params"} =
               Jason.decode!(content)
    end

    # Explicit invalid connect_id is never overwritten.
    for bad_cid <- ["", 123] do
      assert [%{error: false, status: "guidance", content: content}] =
               SessionToolDispatch.execute(
                 [
                   %{
                     id: "r-bad-cid",
                     name: "im_api.slack.get_user_info",
                     args: %{"connect_id" => bad_cid, "user" => "U123"}
                   }
                 ],
                 ctx
               )

      assert %{"status" => "guidance", "guidance_reason" => "invalid_params"} =
               Jason.decode!(content)
    end

    # 0 Slack connects -> fail closed.
    SystemsRuntime.put_env(:salix_agent, :im_ergo_test_connects, [
      %{"connect_id" => "internal", "provider" => "internal"}
    ])

    assert [%{error: false, status: "guidance", content: zero_content}] =
             SessionToolDispatch.execute(
               [%{id: "r-zero", name: "im_api.slack.get_user_info", args: %{"user" => "U123"}}],
               ctx
             )

    assert %{"status" => "guidance", "guidance_reason" => "invalid_params"} =
             Jason.decode!(zero_content)

    # 2 visible Slack connects -> fail closed.
    SystemsRuntime.put_env(:salix_agent, :im_ergo_test_connects, [
      %{"connect_id" => "internal", "provider" => "internal"},
      %{"connect_id" => "slack-1", "provider" => "slack"},
      %{"connect_id" => "slack-2", "provider" => "slack"}
    ])

    assert [%{error: false, status: "guidance", content: multi_content}] =
             SessionToolDispatch.execute(
               [%{id: "r-multi", name: "im_api.slack.get_user_info", args: %{"user" => "U123"}}],
               ctx
             )

    assert %{"status" => "guidance", "guidance_reason" => "invalid_params"} =
             Jason.decode!(multi_content)

    refute_received {:im_call, _, _, _}
  end

  test "connect_id inference respects plugin visibility and acting-person isolation", %{ctx: ctx} do
    # Plugin policy hiding slack blocks inference even when a slack connect exists.
    hidden_ctx =
      SalixAgent.TestSupport.with_plugin_projection(ctx,
        tool_prefixes: ["im_api.internal."],
        disabled_tool_prefixes: ["im_api.slack."]
      )

    assert :none = ImRouter.sole_visible_read_connect_id("im_api.slack.get_user_info", hidden_ctx)

    # Acting-person isolation: person A sees 1 Slack connect, person B sees 2 Slack connects.
    SystemsRuntime.put_env(:salix_agent, :im_ergo_test_connects, fn context ->
      case get_in(context, ["acting", "source_message_id"]) do
        "src_single" ->
          [
            %{"connect_id" => "internal", "provider" => "internal"},
            %{"connect_id" => "slack-a", "provider" => "slack"}
          ]

        "src_multi" ->
          [
            %{"connect_id" => "internal", "provider" => "internal"},
            %{"connect_id" => "slack-b1", "provider" => "slack"},
            %{"connect_id" => "slack-b2", "provider" => "slack"}
          ]

        _ ->
          [%{"connect_id" => "internal", "provider" => "internal"}]
      end
    end)

    origin_single = %{
      "provider" => "slack",
      "source_message_id" => "src_single",
      "source_actor_type" => "user",
      "sender_user_id" => "U_A",
      "connect_id" => "slack-a",
      "channel_id" => "C_A",
      "message_ts" => "1.0"
    }

    origin_multi = %{
      "provider" => "slack",
      "source_message_id" => "src_multi",
      "source_actor_type" => "user",
      "sender_user_id" => "U_B",
      "connect_id" => "slack-b1",
      "channel_id" => "C_B",
      "message_ts" => "2.0"
    }

    acting_ctx =
      ctx
      |> Map.merge(%{
        acting: :unnamed,
        trusted_origins: [origin_single, origin_multi],
        source_message_ids: ["src_single", "src_multi"]
      })

    [prepared_single, prepared_multi] =
      Tools.prepare_for_dispatch(
        [
          %{
            id: "c-single",
            name: "im_api.slack.get_user_info",
            args: %{"user" => "U1"},
            acting_source_message_id: "src_single"
          },
          %{
            id: "c-multi",
            name: "im_api.slack.get_user_info",
            args: %{"user" => "U2"},
            acting_source_message_id: "src_multi"
          }
        ],
        acting_ctx
      )

    refute prepared_single[:guidance_reason]
    assert prepared_single[:args] == %{"connect_id" => "slack-a", "user_id" => "U1"}

    assert prepared_multi[:guidance_reason] == "invalid_params"
    refute Map.has_key?(prepared_multi[:args], "connect_id")
  end

  test "connect_id inference uses static manual and skips list_connects/2 and provider_manual/3 for connect-optional and write ops",
       %{ctx: ctx} do
    prev_counter_pid = SystemsRuntime.get_env(:salix_agent, :im_ergo_counter_pid)
    SystemsRuntime.put_env(:salix_agent, :im_ergo_counter_pid, self())
    on_exit(fn -> restore_env(:im_ergo_counter_pid, prev_counter_pid) end)

    # Connect-optional read op (e.g. group search) without connect_id: zero dynamic lookups.
    assert :none = ImRouter.sole_visible_read_connect_id("im_api.slack.group_search", ctx)

    assert %{"query" => "deploy"} ==
             Tools.normalize_tool_params("im_api.slack.group_search", %{"query" => "deploy"}, ctx)

    # Write op without connect_id: zero dynamic lookups.
    assert :none = ImRouter.sole_visible_read_connect_id("im_api.slack.post_channel_message", ctx)

    assert %{"channel" => "C123", "text" => "hi"} ==
             Tools.normalize_tool_params(
               "im_api.slack.post_channel_message",
               %{"channel" => "C123", "text" => "hi"},
               ctx
             )

    refute_received {:im_list_connects, 2}
    refute_received {:im_provider_manual, 3, _}

    # Connect-required read op still infers sole connect via static manual (0 provider_manual/3 calls).
    assert {:ok, "slack-1"} =
             ImRouter.sole_visible_read_connect_id("im_api.slack.get_user_info", ctx)

    assert_received {:im_list_connects, 2}
    refute_received {:im_provider_manual, 3, _}
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:salix_agent, key, value)
end
