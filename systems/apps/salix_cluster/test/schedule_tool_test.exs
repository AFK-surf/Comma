defmodule SalixCluster.ScheduleToolTest do
  @moduledoc """
  `SalixAgent.Tools.Schedules` canonical tools wired to the real
  `SalixCluster.Schedules` store through the `:schedules_mod` runtime seam.
  Lives in salix_cluster because salix_agent cannot depend on salix_cluster.

  Covers create → list → delete through the tool functions, the fired
  delivery path (Fake S3 backend, `Schedules.run_once` with clock injection,
  observed on the internal session ledger — rpc is the only delivery protocol
  since plan §3.2 step 4), ownership semantics on delete, argument
  validation, and the nil-seam error path.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixAgent.Tools.Schedules, as: Tool
  alias SalixAgent.TestSupport.SessionData
  alias SalixCluster.Schedules
  alias SalixStore.Ids

  defmodule FakeIMProvider do
    @behaviour SalixAgent.Tools.ImRouter

    def set_owner(pid), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :owner}, pid)

    def set_chat_history(messages) when is_list(messages),
      do: SystemsRuntime.PersistentTerm.put({__MODULE__, :chat_history}, messages)

    def clear_owner do
      SystemsRuntime.PersistentTerm.erase({__MODULE__, :owner})
      SystemsRuntime.PersistentTerm.erase({__MODULE__, :chat_history})
    end

    @impl true
    def list_connects(_agent_id),
      do: {:ok, [%{"connect_id" => "fs-reminders", "provider" => "feishu"}]}

    @impl true
    def provider_manual("feishu") do
      {:ok,
       %{
         "provider" => "feishu",
         "apis" => [
           %{
             "name" => "feishu.get_chat_history",
             "safety" => "read",
             "description" => "Read recent messages in a Feishu chat.",
             "parameters" => %{
               "chat_id" => "Required source chat ID."
             },
             "required_params" => ["chat_id"]
           },
           %{
             "name" => "feishu.send_text",
             "description" => "Send a proactive Feishu group message.",
             "parameters" => %{
               "receive_id" => "Target chat id.",
               "text" => "Message body.",
               "mentions" => "Structured person mentions.",
               "mention_all" => "Whether to mention all members."
             },
             "required_params" => ["receive_id", "text"]
           }
         ]
       }}
    end

    def provider_manual(_provider), do: {:error, :unsupported}

    @impl true
    def call_api(agent_id, provider, api, args) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
        {:im_provider_call, agent_id, provider, api, args}
      )

      case api do
        "feishu.get_chat_history" ->
          history = SystemsRuntime.PersistentTerm.get({__MODULE__, :chat_history}, [])
          {:ok, %{"messages" => history}}

        _ ->
          {:ok, %{"message_id" => "om_scheduled"}}
      end
    end
  end

  defmodule SourceDrivenCheckbackLLM do
    @behaviour SalixAgent.LLM

    @impl true
    def complete(messages, _tools) do
      completed =
        messages
        |> Enum.reverse()
        |> Enum.take_while(&(to_string(field(&1, :role)) != "user"))
        |> Enum.reverse()
        |> Enum.flat_map(&completed_tool_results/1)

      case List.last(completed) do
        nil ->
          {:assistant, "checking latest chat history",
           [
             %{
               id: next_id("read"),
               name: "call",
               args: %{
                 "tool" => "im_api.feishu.get_chat_history",
                 "params" => %{"connect_id" => "fs-reminders", "chat_id" => "oc_team"}
               }
             }
           ]}

        last_content ->
          case Jason.decode(last_content) do
            {:ok, %{"messages" => history}} when is_list(history) ->
              if Enum.any?(history, &(&1["answered"] == true)) do
                {:assistant, "already answered, staying silent", [done_call()]}
              else
                {:assistant, "still unanswered, posting verified answer",
                 [
                   %{
                     id: next_id("send"),
                     name: "call",
                     args: %{
                       "tool" => "im_api.feishu.send_text",
                       "params" => %{
                         "connect_id" => "fs-reminders",
                         "receive_id" => "oc_team",
                         "text" => "Verified answer after checkback",
                         "mentions" => [],
                         "mention_all" => false
                       }
                     }
                   }
                 ]}
              end

            _ ->
              {:assistant, "done", [done_call()]}
          end
      end
    end

    @impl true
    def complete_stream(messages, tools, _on_delta), do: complete(messages, tools)

    @impl true
    def complete_stream(messages, tools, _on_delta, _opts), do: complete(messages, tools)

    defp completed_tool_results(msg) do
      role = to_string(field(msg, :role))
      content = content_text(field(msg, :content))

      case {role, Jason.decode(content)} do
        {"runtime", {:ok, %{"type" => "tool_call_completed", "result" => %{"content" => body}}}}
        when is_binary(body) ->
          [body]

        {"tool", {:ok, %{"status" => "running"}}} ->
          []

        {"tool", _} ->
          [content]

        _ ->
          []
      end
    end

    defp done_call do
      %{
        id: next_id("end_turn"),
        name: "end_turn",
        args: %{"outcome" => "done", "no_reply" => true}
      }
    end

    defp next_id(prefix),
      do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive, :monotonic])}"

    defp content_text(value) when is_binary(value), do: value

    defp content_text(blocks) when is_list(blocks) do
      Enum.map_join(blocks, "\n", fn
        %{"text" => text} when is_binary(text) -> text
        %{text: text} when is_binary(text) -> text
        text when is_binary(text) -> text
        other -> inspect(other)
      end)
    end

    defp content_text(nil), do: ""
    defp content_text(other), do: inspect(other)

    defp field(msg, key) when is_map(msg),
      do: Map.get(msg, key, Map.get(msg, Atom.to_string(key)))
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    start_supervised!(SalixStore.S3.Fake)

    # Schedules live in the node-global control Postgres now, which no
    # S3.Fake.reset can clear — every file expecting a clean slate truncates.
    SalixStore.Repo.query!("WITH _r AS (DELETE FROM schedule_runs) DELETE FROM schedules")

    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_im_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    start_supervised!(SalixAgent.LLM.Mock)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)

    prev_mod = SystemsRuntime.get_env(:salix_agent, :schedules_mod)
    SystemsRuntime.put_env(:salix_agent, :schedules_mod, SalixCluster.Schedules)
    # The pause gate reads each Agent's Group through the bound Group port.
    prev_group_context = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      FakeIMProvider.clear_owner()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend)
      SystemsRuntime.put_env(:salix_agent, :schedules_mod, prev_mod)
      restore(:salix_agent, :llm, prev_llm)
      restore(:salix_agent, :im_provider_mod, prev_im_provider)
      restore(:salix_agent, :group_context_mod, prev_group_context)
    end)

    # The delivery ingress reads the target's control record, so the calling
    # agent must exist on the control plane the way it does in production.
    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id, %{})

    {:ok,
     ctx: %{
       agent_id: agent_id,
       session_id: "ses1_1200000000000000001",
       state: nil
     }}
  end

  describe "create / list / delete through the tool" do
    test "round-trips against the real cluster store", %{ctx: ctx} do
      out =
        Tool.create_schedule(
          %{
            "interval_minutes" => 5,
            "prompt" => "do the thing"
          },
          ctx
        )

      sched = Jason.decode!(out)
      id = sched["id"]
      assert Ids.valid_schedule_id?(id)
      assert sched["agent_id"] == ctx.agent_id
      assert sched["session_id"] == ctx.session_id
      assert sched["interval_minutes"] == 5
      assert sched["prompt"] == "do the thing"
      assert sched["last_run"] == nil

      # the created schedule is real in the cluster store
      assert {:ok, stored} = Schedules.get(id)
      assert stored["agent_id"] == ctx.agent_id
      assert stored["prompt"] == "do the thing"

      # list returns only the calling agent's schedules
      other_id = Ids.new_schedule_id()

      {:ok, _} =
        Schedules.create(other_id, %{
          agent_id: "someone-else",
          interval_minutes: 5,
          prompt: "not yours"
        })

      listed = Jason.decode!(Tool.list_schedules(%{}, ctx))
      assert Enum.map(listed, & &1["id"]) == [id]

      # delete by id
      out = Tool.delete_schedule(%{"schedule_id" => id}, ctx)
      assert Jason.decode!(out) == %{"status" => "deleted", "schedule_id" => id}
      assert {:error, :not_found} = Schedules.get(id)
      assert Jason.decode!(Tool.list_schedules(%{}, ctx)) == []

      # the other agent's schedule is untouched
      assert {:ok, _} = Schedules.get(other_id)
    end

    test "records who it acts for, and never lets an update change that", %{ctx: ctx} do
      # A fire acts for its creator, so the creator is recorded when the
      # schedule is made — at fire time there is no one to ask. It is the
      # person behind the activation's sealed origin.
      creator = "provider_user|cnx1|U_A"

      call_ctx =
        Map.put(
          ctx,
          :acting,
          {:person,
           %{
             "principal_ref" => %{"connect_id" => "cnx1", "subject_id" => "U_A"}
           }, nil}
        )

      out =
        Tool.create_schedule(%{"interval_minutes" => 5, "prompt" => "the daily digest"}, call_ctx)

      id = Jason.decode!(out)["id"]
      assert {:ok, stored} = Schedules.get(id)
      assert stored["ifc_creator"] == creator

      assert %{
               "authority" => %{
                 "integrity" => "command",
                 "principal" => "schedule|sch|" <> ^creator
               }
             } =
               SalixAgent.Principal.schedule_origin("sch", stored["ifc_creator"])

      # An update that could rewrite it would be a way to retarget someone
      # else's schedule onto your own permissions.
      assert {:ok, updated} =
               Schedules.update(id, %{
                 "prompt" => "still mine",
                 "ifc_creator" => "provider_user|cnx1|U_B"
               })

      assert updated["prompt"] == "still mine"
      assert updated["ifc_creator"] == creator
    end

    test "records whether it was asked for in a private chat, and keeps it", %{ctx: ctx} do
      acting = fn context ->
        Map.put(
          ctx,
          :acting,
          {:person,
           %{
             "provider" => "slack",
             "provider_context" => context,
             "principal_ref" => %{"connect_id" => "cnx1", "subject_id" => "U_A"}
           }, nil}
        )
      end

      stored = fn call_ctx ->
        out =
          Tool.create_schedule(%{"run_at" => "2031-01-01T09:00:00Z", "prompt" => "x"}, call_ctx)

        {:ok, stored} = Schedules.get(Jason.decode!(out)["id"])
        stored
      end

      dm = stored.(acting.(%{"connect_id" => "cnx1", "channel_id" => "D0DM"}))

      assert dm["origin_chat"] == %{
               "provider" => "slack",
               "connect_id" => "cnx1",
               "chat_id" => "D0DM",
               "private" => true
             }

      channel = stored.(acting.(%{"connect_id" => "cnx1", "channel_id" => "C0TEAM"}))
      assert channel["origin_chat"]["private"] == false

      # Asked in a private chat, posting to a group the agent names.
      out =
        Tool.create_schedule(
          %{
            "cron" => "0 10 * * *",
            "timezone" => "Asia/Shanghai",
            "prompt" => "post the numbers to the ops group",
            "deliver_to" => %{
              "provider" => "slack",
              "chat_id" => "C0OPS",
              "chat_name" => "ops",
              "private" => false
            }
          },
          acting.(%{"connect_id" => "cnx1", "channel_id" => "D0DM"})
        )

      {:ok, ops} = Schedules.get(Jason.decode!(out)["id"])
      assert ops["origin_chat"]["chat_id"] == "D0DM"

      assert ops["deliver_to"] == %{
               "provider" => "slack",
               "chat_id" => "C0OPS",
               "chat_name" => "ops",
               "private" => false
             }

      refute Map.has_key?(dm, "deliver_to")

      assert {:ok, updated} =
               Schedules.update(dm["id"], %{"origin_chat" => %{"private" => false}})

      assert updated["origin_chat"]["private"] == true
    end

    test "a schedule nobody asked for carries no authority", %{ctx: ctx} do
      # No person behind the activation (a fire of a schedule that itself has
      # no creator, or a proactive turn): the schedule delivers unsealed.
      out = Tool.create_schedule(%{"interval_minutes" => 5, "prompt" => "plain"}, ctx)

      assert {:ok, stored} = Schedules.get(Jason.decode!(out)["id"])
      refute Map.has_key?(stored, "ifc_creator")
      assert SalixAgent.Principal.schedule_origin("sch", stored["ifc_creator"]) == nil
    end
  end

  describe "cron through the tool" do
    test "create with cron round-trips and stores cron/timezone, no interval", %{ctx: ctx} do
      out =
        Tool.create_schedule(
          %{
            "cron" => "0 9 * * 1-5",
            "timezone" => "America/New_York",
            "prompt" => "weekday standup"
          },
          ctx
        )

      sched = Jason.decode!(out)
      id = sched["id"]
      assert sched["cron"] == "0 9 * * 1-5"
      assert sched["timezone"] == "America/New_York"
      assert sched["session_id"] == ctx.session_id
      refute Map.has_key?(sched, "interval_minutes")

      assert {:ok, stored} = Schedules.get(id)
      assert stored["cron"] == "0 9 * * 1-5"
      assert stored["agent_id"] == ctx.agent_id
    end

    @cron_rejections [
      {"rejects giving both interval_minutes and cron",
       %{"prompt" => "p", "interval_minutes" => 5, "cron" => "0 9 * * *"},
       "provide exactly one of 'interval_minutes', 'cron', or 'run_at'"},
      {"rejects an unparseable cron expression", %{"prompt" => "p", "cron" => "not a cron"},
       "invalid schedule parameters"},
      {"rejects an unknown timezone",
       %{"prompt" => "p", "cron" => "0 9 * * *", "timezone" => "Mars/Phobos"},
       "'timezone' must be an IANA timezone name, for example Asia/Shanghai"}
    ]

    for {name, args, message} <- @cron_rejections do
      test name, %{ctx: ctx} do
        assert_raise RuntimeError, unquote(message), fn ->
          Tool.create_schedule(unquote(Macro.escape(args)), ctx)
        end
      end
    end

    # Models fill unused numeric fields with zero or an empty string; cron wins.
    @interval_fillers [
      {"cron wins over a zero interval_minutes filler from the model", 0},
      {"cron wins over an empty-string interval_minutes filler from the model", ""}
    ]

    for {name, filler} <- @interval_fillers do
      test name, %{ctx: ctx} do
        out =
          Tool.create_schedule(
            %{
              "prompt" => "daily",
              "cron" => "0 9 * * *",
              "interval_minutes" => unquote(filler)
            },
            ctx
          )

        sched = Jason.decode!(out)
        assert sched["cron"] == "0 9 * * *"
        refute Map.has_key?(sched, "interval_minutes")
        assert {:ok, _} = Schedules.get(sched["id"])
      end
    end
  end

  describe "firing" do
    test "a due one-shot schedule wakes the Router and executes Feishu delivery exactly once" do
      agent_id = SalixAgent.TestSupport.new_agent_id()

      router =
        SalixAgent.TestSupport.create_control_agent!(agent_id, %{
          "name" => "Reminder Router",
          "role" => "router"
        })

      {:ok, session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router)
      {:ok, _pid} = SalixAgent.Fleet.ensure_started(agent_id, create: false)

      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, FakeIMProvider)
      FakeIMProvider.set_owner(SystemsRuntime.Proc.self())

      SalixAgent.LLM.Mock.script([
        {:assistant, "sending the scheduled reminder",
         [
           %{
             id: "scheduled-feishu-send",
             name: "call",
             args: %{
               "tool" => "im_api.feishu.send_text",
               "params" => %{
                 "connect_id" => "fs-reminders",
                 "receive_id" => "oc_team",
                 "text" => "Meeting starts in ten minutes",
                 "mentions" => [%{"user_id" => "ou_owner", "name" => "Owner"}],
                 "mention_all" => false
               }
             }
           }
         ]},
        {:final, "done"}
      ])

      ctx = %{agent_id: agent_id, session_id: session_id, state: nil}

      schedule =
        Tool.create_schedule(
          %{
            "run_at" => "2027-01-02T09:50:00+08:00",
            "prompt" =>
              ~s(Call im_api.feishu.send_text with connect_id="fs-reminders", receive_id="oc_team", text="Meeting starts in ten minutes", mentions=[{"user_id":"ou_owner","name":"Owner"}], mention_all=false.)
          },
          ctx
        )
        |> Jason.decode!()

      run_at = schedule["run_at"]
      schedule_id = schedule["id"]

      assert {:ok, %{fired: [^schedule_id], failed: []}} =
               Schedules.run_once(now: run_at)

      settle_receive(
        {:im_provider_call, ^agent_id, "feishu", "feishu.send_text",
         %{
           "connect_id" => "fs-reminders",
           "params" => %{
             "receive_id" => "oc_team",
             "text" => "Meeting starts in ten minutes",
             "mentions" => [%{"user_id" => "ou_owner", "name" => "Owner"}],
             "mention_all" => false
           }
         }}
      )

      assert {:error, :not_found} = Schedules.get(schedule_id)
      assert {:ok, %{fired: [], already_fired: []}} = Schedules.run_once(now: run_at + 1)
      settle_refute_receive({:im_provider_call, ^agent_id, "feishu", "feishu.send_text", _}, 300)
      assert :ok = SalixAgent.TestSupport.await_session_quiet(agent_id, session_id)
    end

    test "a tool-created schedule fires into the calling agent's session ledger", %{ctx: ctx} do
      prompt =
        ~s(Call im_api.feishu.send_text with connect_id="fs-reminders", receive_id="oc_team", text="Standup in five minutes", mentions=[{"user_id":"ou_owner","name":"Owner"}].)

      out =
        Tool.create_schedule(
          %{
            "interval_minutes" => 5,
            "prompt" => prompt
          },
          ctx
        )

      sched = Jason.decode!(out)
      id = sched["id"]
      t1 = Schedules.next_fire_ms(sched)

      assert {:ok, %{fired: [^id], already_fired: []}} = Schedules.run_once(now: t1)

      # rpc delivery lands on the schedule's target session, exactly once,
      # and the absorbed user message keeps the tool command intact.
      assert {:ok, true} =
               SalixAgent.InternalSessionStore.input_committed?(
                 ctx.agent_id,
                 ctx.session_id,
                 "schedule:#{id}:#{t1}"
               )

      assert eventually(fn -> user_message_count(ctx, prompt) == 1 end)
      assert [message] = absorbed_user_messages(ctx, prompt)
      assert message.content =~ "im_api.feishu.send_text"
      assert message.content =~ "receive_id=\"oc_team\""
      assert :ok = SalixAgent.TestSupport.await_session_quiet(ctx.agent_id, ctx.session_id)
    end

    test "own_work deferred checkback deduplicates, enforces one-shot run_at, fires once, auto-deletes, and allows reuse after firing" do
      agent_id = SalixAgent.TestSupport.new_agent_id()

      router =
        SalixAgent.TestSupport.create_control_agent!(agent_id, %{
          "name" => "Checkback Router",
          "role" => "router"
        })

      {:ok, session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router)
      {:ok, _pid} = SalixAgent.Fleet.ensure_started(agent_id, create: false)

      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, FakeIMProvider)
      SystemsRuntime.put_env(:salix_agent, :llm, SourceDrivenCheckbackLLM)
      FakeIMProvider.set_owner(SystemsRuntime.Proc.self())
      FakeIMProvider.set_chat_history([%{"message_id" => "om_q1", "text" => "open question"}])

      group_id = router["group_id"]

      person_a = %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "source_message_id" => "slack:C_TEAM:1.0",
        "source_participant_id" => "U_A",
        "agent_group_id" => group_id,
        "principal_ref" => %{"connect_id" => "sl_1", "subject_id" => "U_A"}
      }

      person_b = %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "source_message_id" => "slack:C_TEAM:2.0",
        "source_participant_id" => "U_B",
        "agent_group_id" => group_id,
        "principal_ref" => %{"connect_id" => "sl_1", "subject_id" => "U_B"}
      }

      base_ctx =
        %{
          agent_id: agent_id,
          session_id: session_id,
          group_id: group_id,
          tenant_id: router["tenant_id"],
          role: "router",
          runtime_kind: :internal,
          source_message_ids: [person_a["source_message_id"], person_b["source_message_id"]],
          trusted_origins: [person_a, person_b],
          acting: :unnamed,
          visible_reply_guard: :clean,
          visible_reply_phase: :clean
        }
        |> SalixAgent.TestSupport.with_plugin_projection()

      dispatch_ctx =
        Map.put(
          base_ctx,
          :tool_disclosure,
          SalixAgent.ToolDisclosure.materialize("router", :internal, base_ctx)
        )

      call_schedule = fn args ->
        [res] =
          SalixAgent.SessionToolDispatch.execute(
            [%{"id" => "chk1", "name" => "schedule.create", "args" => args}],
            dispatch_ctx
          )

        res
      end

      dedupe_key = "checkback:C_TEAM:1.0"
      prompt1 = "Re-check unanswered question in C_TEAM thread 1.0"

      # 1. own_work: true + run_at + dedupe_key succeeds with no ifc_creator and no receipt.
      res1 =
        call_schedule.(%{
          "own_work" => true,
          "run_at" => "2027-01-02T10:10:00Z",
          "dedupe_key" => dedupe_key,
          "prompt" => prompt1
        })

      refute res1.error
      sched1 = Jason.decode!(res1.content)
      id1 = sched1["id"]
      run_at1 = sched1["run_at"]
      assert sched1["receipt"] == %{"status" => "not_sent"}
      refute Map.has_key?(sched1, "deduplicated")
      assert {:ok, stored1} = Schedules.get(id1)
      refute Map.has_key?(stored1, "ifc_creator")

      # 2. Duplicate call with the same dedupe_key returns deduplicated: true and same id.
      res_dup =
        call_schedule.(%{
          "own_work" => true,
          "run_at" => "2027-01-02T10:15:00Z",
          "dedupe_key" => dedupe_key,
          "prompt" => "duplicate prompt"
        })

      refute res_dup.error
      sched_dup = Jason.decode!(res_dup.content)
      assert sched_dup["id"] == id1
      assert sched_dup["deduplicated"] == true
      assert sched_dup["receipt"] == %{"status" => "not_sent", "reason" => "deduplicated"}
      assert {:ok, [%{"id" => ^id1}]} = Schedules.list_by_agents([agent_id])

      # 3. own_work: true with interval_minutes, cron, or missing dedupe_key fails and writes nothing.
      for bad_args <- [
            %{
              "own_work" => true,
              "interval_minutes" => 5,
              "dedupe_key" => "checkback:bad:interval",
              "prompt" => "bad"
            },
            %{
              "own_work" => true,
              "cron" => "*/5 * * * *",
              "dedupe_key" => "checkback:bad:cron",
              "prompt" => "bad"
            },
            %{
              "own_work" => true,
              "run_at" => "2027-01-02T10:20:00Z",
              "prompt" => "missing dedupe key"
            }
          ] do
        bad_res = call_schedule.(bad_args)
        assert bad_res.error
      end

      assert {:ok, [%{"id" => ^id1}]} = Schedules.list_by_agents([agent_id])

      # 4. Advance clock and run_once: fires once into Router session, reads source,
      # replies once, auto-deletes, and second sweep does not re-send.
      assert {:ok, %{fired: [^id1], failed: []}} = Schedules.run_once(now: run_at1)

      settle_receive(
        {:im_provider_call, ^agent_id, "feishu", "feishu.get_chat_history",
         %{
           "connect_id" => "fs-reminders",
           "params" => %{"chat_id" => "oc_team"}
         }}
      )

      settle_receive(
        {:im_provider_call, ^agent_id, "feishu", "feishu.send_text",
         %{
           "connect_id" => "fs-reminders",
           "params" => %{
             "receive_id" => "oc_team",
             "text" => "Verified answer after checkback",
             "mentions" => [],
             "mention_all" => false
           }
         }}
      )

      assert {:error, :not_found} = Schedules.get(id1)
      assert {:ok, %{fired: [], already_fired: []}} = Schedules.run_once(now: run_at1 + 1)
      settle_refute_receive({:im_provider_call, ^agent_id, "feishu", "feishu.send_text", _}, 300)

      session_ctx = %{agent_id: agent_id, session_id: session_id}
      assert eventually(fn -> user_message_count(session_ctx, prompt1) == 1 end)
      assert :ok = SalixAgent.TestSupport.await_session_quiet(agent_id, session_id)

      # 5. After auto-deletion, a future run_at with the same dedupe_key creates,
      # fires once, reads updated source showing an answer, and stays silent.
      FakeIMProvider.set_chat_history([
        %{"message_id" => "om_q1", "text" => "open question"},
        %{"message_id" => "om_a1", "text" => "already answered", "answered" => true}
      ])

      prompt2 = "Re-check follow-up question in C_TEAM thread 1.0"

      res2 =
        call_schedule.(%{
          "own_work" => true,
          "run_at" => "2027-01-02T11:10:00Z",
          "dedupe_key" => dedupe_key,
          "prompt" => prompt2
        })

      refute res2.error
      sched2 = Jason.decode!(res2.content)
      id2 = sched2["id"]
      run_at2 = sched2["run_at"]
      assert id2 == id1
      refute Map.has_key?(sched2, "deduplicated")
      assert {:ok, %{fired: [^id2], failed: []}} = Schedules.run_once(now: run_at2)

      settle_receive(
        {:im_provider_call, ^agent_id, "feishu", "feishu.get_chat_history",
         %{
           "connect_id" => "fs-reminders",
           "params" => %{"chat_id" => "oc_team"}
         }}
      )

      settle_refute_receive({:im_provider_call, ^agent_id, "feishu", "feishu.send_text", _}, 300)
      assert {:error, :not_found} = Schedules.get(id2)
      assert eventually(fn -> user_message_count(session_ctx, prompt2) == 1 end)
      assert :ok = SalixAgent.TestSupport.await_session_quiet(agent_id, session_id)
    end
  end

  describe "ownership and validation errors" do
    test "deleting another agent's schedule raises schedule not found", %{ctx: ctx} do
      id = Ids.new_schedule_id()

      {:ok, _} =
        Schedules.create(id, %{agent_id: "someone-else", interval_minutes: 5, prompt: "p"})

      assert_raise RuntimeError, "schedule not found", fn ->
        Tool.delete_schedule(%{"schedule_id" => id}, ctx)
      end

      # still there — ownership check rejected before delete
      assert {:ok, _} = Schedules.get(id)
    end

    @argument_errors [
      {"deleting an unknown id raises schedule not found", :delete_schedule,
       %{"schedule_id" => "sched-nope"}, "schedule not found"},
      {"create requires prompt", :create_schedule, %{"interval_minutes" => 5},
       "'prompt' is required"},
      {"create requires one of interval_minutes, cron, or run_at", :create_schedule,
       %{"prompt" => "p"}, "provide exactly one of 'interval_minutes', 'cron', or 'run_at'"},
      {"create requires a positive integer interval_minutes", :create_schedule,
       %{"prompt" => "p", "interval_minutes" => 0},
       "'interval_minutes' must be a positive integer"},
      {"delete requires schedule_id", :delete_schedule, %{}, "'schedule_id' is required"}
    ]

    for {name, action, args, message} <- @argument_errors do
      test name, %{ctx: ctx} do
        assert_raise RuntimeError, unquote(message), fn ->
          apply(Tool, unquote(action), [unquote(Macro.escape(args)), ctx])
        end
      end
    end
  end

  describe "seam" do
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  # The user messages the woken round absorbed into the transcript with
  # exactly this content — the rpc-world equivalent of the staged inbox
  # payload the pre-cutover tests inspected.
  defp absorbed_user_messages(ctx, content) do
    case SessionData.read(ctx.agent_id, ctx.session_id) do
      {:ok, state} ->
        Enum.filter(state.messages, &(&1.role == "user" and &1.content == content))

      _ ->
        []
    end
  end

  defp user_message_count(ctx, content), do: length(absorbed_user_messages(ctx, content))

  # Settles until the condition holds; it fails on clock time if it never does.
  defp eventually(fun, _retries \\ nil), do: settle_until(fun)
end
