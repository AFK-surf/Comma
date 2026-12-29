defmodule SalixAgent.ScheduleReceiptTest do
  @moduledoc """
  The confirmation a person gets from the platform after a Router creates a
  schedule for them (`SalixAgent.Tools.ScheduleReceipt`), through the real
  `schedule.create` dispatch.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{SessionToolDispatch, ToolDisclosure}

  defmodule Store do
    @moduledoc false
    def create(id, params) do
      record = params |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.put("id", id)
      SystemsRuntime.Proc.send(owner(), {:created, record})
      {:ok, record}
    end

    # A weekly schedule: the next fire after the last one is a week later.
    def next_fire_ms(%{"last_run" => last}) when is_integer(last), do: last + 7 * 24 * 3_600_000
    def next_fire_ms(_schedule), do: 1_796_518_800_000

    defp owner, do: SystemsRuntime.get_env(:salix_agent, :schedule_receipt_test_pid)
  end

  defmodule IM do
    @moduledoc false
    @behaviour SalixAgent.Tools.ImRouter

    @apis %{
      "lark" => {"lark.send_message", ~w(chat_id reply_to text)},
      "feishu" => {"feishu.reply_text", ~w(chat_id chat_type message_id reply_in_thread text)},
      "slack" => {"slack.reply_message", ~w(channel thread_ts text)}
    }

    @impl true
    def list_connects(_agent_id),
      do:
        {:ok,
         [
           %{"connect_id" => "lk1", "provider" => "lark"},
           %{"connect_id" => "fs1", "provider" => "feishu"},
           %{"connect_id" => "sl1", "provider" => "slack"}
         ]}

    @impl true
    def provider_manual(provider) do
      case @apis[provider] do
        {name, fields} ->
          {:ok,
           %{
             "provider" => provider,
             "apis" => [
               %{
                 "name" => name,
                 "roles" => ["router", "worker"],
                 "safety" => "write",
                 "description" => "Send a message.",
                 "input_schema" => %{
                   "type" => "object",
                   "properties" => Map.new(fields, &{&1, %{}})
                 }
               }
             ]
           }}

        nil ->
          {:error, :unsupported}
      end
    end

    @impl true
    def provider_manual(provider, _agent_id), do: provider_manual(provider)

    @impl true
    def call_api(_agent_id, provider, api, args) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_agent, :schedule_receipt_test_pid),
        {:sent, provider, api, args["params"]}
      )

      case SystemsRuntime.get_env(:salix_agent, :schedule_receipt_test_send) do
        :fail -> {:error, "provider is down"}
        _ -> {:ok, %{"message_id" => "om_receipt", "chat_id" => "oc_team", "ts" => "2.0"}}
      end
    end
  end

  setup do
    keys = [:schedules_mod, :im_provider_mod]
    previous = Map.new(keys, &{&1, SystemsRuntime.get_env(:salix_agent, &1)})
    SystemsRuntime.put_env(:salix_agent, :schedules_mod, Store)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, IM)
    SystemsRuntime.put_env(:salix_agent, :schedule_receipt_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_agent, :schedule_receipt_test_pid)
      SystemsRuntime.delete_env(:salix_agent, :schedule_receipt_test_send)

      for {key, value} <- previous do
        if value,
          do: SystemsRuntime.put_env(:salix_agent, key, value),
          else: SystemsRuntime.delete_env(:salix_agent, key)
      end
    end)
  end

  @lark %{
    "provider" => "lark",
    "source_actor_type" => "provider_user",
    "source_message_id" => "im_provider:lark:om_ask",
    "agent_group_id" => "grp1",
    "source_text" => "每周日早上 9 点提醒大家交周报",
    "provider_context" => %{
      "connect_id" => "lk1",
      "chat_id" => "oc_team",
      "chat_type" => "group",
      "message_id" => "om_ask"
    }
  }

  @weekly %{
    "prompt" => "send the weekly report reminder",
    "cron" => "0 9 * * 0",
    "timezone" => "Asia/Shanghai",
    "title" => "周报提醒 · 全员"
  }

  test "a person who asked in Lark gets the confirmation with two dated fire times" do
    result = create(@weekly, ctx_for(@lark))

    refute result.error

    assert %{"receipt" => %{"status" => "sent"}, "name" => "周报提醒 · 全员"} =
             Jason.decode!(result.content)

    assert_received {:created, %{"name" => "周报提醒 · 全员"}}
    assert_received {:sent, "lark", "lark.send_message", params}
    assert params["chat_id"] == "oc_team"
    assert params["reply_to"] == "om_ask"

    assert params["text"] ==
             "⏰ 定时已建好：周报提醒 · 全员\n下次：2026-12-06 周日 09:00，再下次：2026-12-13 周日 09:00（Asia/Shanghai）"

    # The confirmation is not the Router's answer: no egress fact of it rides
    # on the result, so the person's pending reply stays open.
    refute Enum.any?(List.wrap(result[:events]), &egress?/1)

    # The same send made as the Router's own call carries one.
    [direct] =
      SessionToolDispatch.execute(
        [
          %{
            "id" => "d1",
            "name" => "im_api.lark.send_message",
            "args" => %{
              "connect_id" => "lk1",
              "chat_id" => "oc_team",
              "reply_to" => "om_ask",
              "text" => "Done"
            }
          }
        ],
        ctx_for(@lark)
      )

    assert Enum.any?(List.wrap(direct[:events]), &egress?/1)
  end

  defp egress?(event), do: is_map(event) and Map.has_key?(event, "egress")

  test "a person who asked in Feishu or Slack gets it under their message too" do
    feishu = %{
      @lark
      | "provider" => "feishu",
        "source_message_id" => "im_provider:feishu:om_fs",
        "provider_context" => %{
          "connect_id" => "fs1",
          "chat_id" => "oc_fs",
          "chat_type" => "group",
          "message_id" => "om_fs"
        }
    }

    create(@weekly, ctx_for(feishu))
    assert_received {:sent, "feishu", "feishu.reply_text", params}

    assert Map.take(params, ~w(chat_id chat_type message_id reply_in_thread)) == %{
             "chat_id" => "oc_fs",
             "chat_type" => "group",
             "message_id" => "om_fs",
             "reply_in_thread" => true
           }

    slack = %{
      @lark
      | "provider" => "slack",
        "source_message_id" => "im_provider:slack:1.0",
        "source_text" => "remind the team every Sunday at 9",
        "provider_context" => %{
          "connect_id" => "sl1",
          "channel_id" => "C1",
          "message_ts" => "1.0"
        }
    }

    create(Map.delete(@weekly, "title"), ctx_for(slack))
    assert_received {:sent, "slack", "slack.reply_message", params}
    assert Map.take(params, ~w(channel thread_ts)) == %{"channel" => "C1", "thread_ts" => "1.0"}

    assert params["text"] =~
             "⏰ Schedule set\nNext: 2026-12-06 Sun 09:00, then 2026-12-13 Sun 09:00"
  end

  test "a reminder shows in the asker's time, not UTC" do
    slack = %{
      @lark
      | "provider" => "slack",
        "source_message_id" => "im_provider:slack:1.0",
        "source_text" => "明早 9 点提醒我跟进用量页",
        "provider_context" => %{
          "connect_id" => "sl1",
          "channel_id" => "C1",
          "message_ts" => "1.0"
        }
    }

    create(
      %{"prompt" => "remind them", "run_at" => "2026-12-06T09:00:00+08:00", "title" => "跟进用量页"},
      ctx_for(slack)
    )

    assert_received {:sent, "slack", "slack.reply_message", params}
    assert params["text"] == "⏰ 定时已建好：跟进用量页\n时间：2026-12-06 周日 09:00，只这一次（UTC+8）"

    create(
      %{
        "prompt" => "check the balance",
        "interval_minutes" => 15,
        "timezone" => "Asia/Shanghai",
        "title" => "查余额"
      },
      ctx_for(slack)
    )

    assert_received {:sent, "slack", "slack.reply_message", params}

    assert params["text"] ==
             "⏰ 定时已建好：查余额\n下次：2026-12-06 周日 09:00，之后每 15 分钟一次（Asia/Shanghai）"
  end

  test "an unknown timezone drops from a one-time reminder and rejects a cron one" do
    create(
      %{
        "prompt" => "remind them",
        "run_at" => "2026-12-06T09:00:00+08:00",
        "timezone" => "UTC+8",
        "title" => "跟进用量页"
      },
      ctx_for(@lark)
    )

    assert_received {:created, record}
    refute Map.has_key?(record, "timezone")
    assert_received {:sent, "lark", "lark.send_message", params}
    assert params["text"] =~ "（UTC+8）"

    create(
      %{
        "prompt" => "remind the team",
        "cron" => "0 9 * * 0",
        "timezone" => "Beijing",
        "title" => "周报"
      },
      ctx_for(@lark)
    )

    refute_received {:created, _}
  end

  test "the Router's own follow-up and a schedule firing as the source send nothing" do
    result =
      create(
        %{
          "prompt" => "re-check unanswered question",
          "run_at" => "2026-12-28T10:10:00Z",
          "own_work" => true,
          "dedupe_key" => "checkback:oc_team:om_ask"
        },
        ctx_for(@lark)
      )

    refute result.error
    assert %{"receipt" => %{"status" => "not_sent"}} = Jason.decode!(result.content)
    assert_received {:created, own_record}
    refute Map.has_key?(own_record, "ifc_creator")

    other =
      @lark
      |> Map.put("source_message_id", "im_provider:lark:om_other")
      |> Map.put("source_participant_id", "u_other")

    multi_ctx =
      ctx_for(@lark)
      |> Map.put(:source_message_ids, [@lark["source_message_id"], other["source_message_id"]])
      |> Map.put(:trusted_origins, [@lark, other])
      |> Map.put(:acting, :unnamed)

    multi_result =
      create(
        %{
          "prompt" => "re-check unanswered group question",
          "run_at" => "2026-12-28T10:10:00Z",
          "own_work" => true,
          "dedupe_key" => "checkback:oc_team:om_multi"
        },
        multi_ctx
      )

    refute multi_result.error
    assert %{"receipt" => %{"status" => "not_sent"}} = Jason.decode!(multi_result.content)
    assert_received {:created, multi_own_record}
    refute Map.has_key?(multi_own_record, "ifc_creator")

    # own_work: true rejects recurring modes and missing dedupe_key without creating a schedule.
    for invalid_args <- [
          Map.merge(@weekly, %{"own_work" => true, "dedupe_key" => "checkback:cron"}),
          %{
            "prompt" => "recurring checkback",
            "interval_minutes" => 10,
            "own_work" => true,
            "dedupe_key" => "checkback:interval"
          },
          %{
            "prompt" => "missing dedupe key",
            "run_at" => "2026-12-28T10:10:00Z",
            "own_work" => true
          }
        ] do
      rejected = create(invalid_args, multi_ctx)
      assert rejected.error
      refute_received {:created, _}
    end

    firing = %{
      "provider" => "internal",
      "source_actor_type" => "provider_system",
      "source_message_id" => "schedule:sch1_1:1796000000000",
      "agent_group_id" => "grp1"
    }

    result = create(@weekly, ctx_for(firing, :source))
    assert %{"receipt" => %{"status" => "not_sent"}} = Jason.decode!(result.content)
    refute_received {:sent, _, _, _}
  end

  test "a failed send keeps the schedule and says the confirmation failed" do
    SystemsRuntime.put_env(:salix_agent, :schedule_receipt_test_send, :fail)
    result = create(@weekly, ctx_for(@lark))

    refute result.error

    assert %{"id" => "sch1_" <> _, "receipt" => %{"status" => "failed"}} =
             Jason.decode!(result.content)
  end

  defp create(args, ctx) do
    [result] =
      SessionToolDispatch.execute(
        [%{"id" => "c1", "name" => "schedule.create", "args" => args}],
        ctx
      )

    result
  end

  defp ctx_for(origin, kind \\ :person) do
    source = origin["source_message_id"]

    base =
      %{
        agent_id: "agt1_router",
        session_id: "ses1_0000000000000093001",
        group_id: "grp1",
        tenant_id: "ten1",
        role: "router",
        runtime_kind: :internal,
        source_message_ids: [source],
        trusted_origins: [origin],
        acting: {kind, origin, source},
        visible_reply_guard: :clean,
        visible_reply_phase: :clean
      }
      |> SalixAgent.TestSupport.with_plugin_projection()

    Map.put(base, :tool_disclosure, ToolDisclosure.materialize("router", :internal, base))
  end
end
