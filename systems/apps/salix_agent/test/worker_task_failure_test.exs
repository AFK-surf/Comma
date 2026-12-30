defmodule SalixAgent.WorkerTaskFailureTest do
  require SystemsRuntime.Proc

  @moduledoc """
  A Task Worker whose model answers with nothing, or fails for good, drives
  whole rounds through `SalixAgent.Server` with a scripted model and a
  recording IM provider. Staging 2026-10-08: such a Worker sent requests that
  ended with its own empty response, which the provider refused as assistant
  prefill, and it stopped without telling its Task.
  """

  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{Fleet, Server}
  alias SalixAgent.LLM.Mock

  @session_id "ses1_0000000000000000977"
  @task "cnv1_0000000000000000977"
  @source_message_id "msg1_0000000000000000977"
  @group_id "grp1_0000000000000000977"
  @encoded_source "groupconv:#{@task}:#{@source_message_id}:par1_0000000000000000977"
  @owner_key {__MODULE__, :owner}
  # The model request time limit in the lost-call tests (600 s in production),
  # and the idle recovery gap between the first two lost calls.
  @llm_limit_ms 5_000
  @recovery_gap_ms 5_000

  # The scripted model, recording each request's messages.
  defmodule RecordingLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM

    @impl true
    def complete(messages, tools) do
      record(messages)
      Mock.complete(messages, tools)
    end

    @impl true
    def complete_stream(messages, tools, on_delta),
      do: complete_stream(messages, tools, on_delta, [])

    @impl true
    def complete_stream(messages, tools, on_delta, opts) do
      record(messages, on_delta)
      Mock.complete_stream(messages, tools, on_delta, opts)
    end

    defp record(messages, on_delta \\ nil) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({SalixAgent.WorkerTaskFailureTest, :owner}),
        {:llm, messages}
      )

      case SystemsRuntime.PersistentTerm.get({SalixAgent.WorkerTaskFailureTest, :lost}, nil) do
        # The model accepts the request and never answers.
        :silent -> SystemsClock.sleep(3_600_000)
        # The model starts its answer and is still writing it at the limit.
        :writes -> keep_writing(on_delta)
        # The job that makes the request dies.
        :dies -> SystemsRuntime.Proc.exit(self(), :kill)
        nil -> :ok
      end
    end

    defp keep_writing(on_delta) do
      on_delta.("Part of a long answer. ")
      SystemsClock.sleep(3_600_000)
    end
  end

  defmodule RecordingIMProvider do
    @moduledoc false
    @behaviour SalixAgent.Tools.ImRouter

    @impl true
    def list_connects(_agent_id),
      do: {:ok, [%{"connect_id" => "internal", "provider" => "internal"}]}

    @impl true
    def provider_manual("internal") do
      {:ok,
       %{
         "provider" => "internal",
         "apis" => [
           %{
             "name" => "internal.send_message",
             "safety" => "write",
             "description" => "Send an internal conversation message.",
             "parameters" => %{
               "conversation_id" => "Conversation id.",
               "content" => "Message content."
             },
             "required_params" => ["conversation_id", "content"]
           }
         ]
       }}
    end

    def provider_manual(_provider), do: {:error, :unsupported}

    @impl true
    def call_api(agent_id, provider, api, args) do
      owner = SystemsRuntime.PersistentTerm.get({SalixAgent.WorkerTaskFailureTest, :owner})
      SystemsRuntime.Proc.send(owner, {:im_provider_call, agent_id, provider, api, args})

      if SystemsRuntime.PersistentTerm.get({SalixAgent.WorkerTaskFailureTest, :refuses}, false),
        do: {:error, :unavailable},
        else: {:ok, %{"ok" => true, "inserted" => true}}
    end
  end

  defmodule StopLog do
    @moduledoc false
    def log(%{meta: %{event: "worker_task_model_stop"} = meta}, %{config: %{owner: owner}}),
      do: SystemsRuntime.Proc.send(owner, {:model_stop_log, meta})

    def log(_event, _config), do: :ok
  end

  defmodule TestVisibleReply do
    @moduledoc false
    @behaviour SalixAgent.VisibleReply

    @impl true
    def authorize(_agent_id, _scope), do: :ok
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()

    previous = %{
      s3: SystemsRuntime.get_env(:salix_store, :s3_backend),
      llm: SystemsRuntime.get_env(:salix_agent, :llm),
      im: SystemsRuntime.get_env(:salix_agent, :im_provider_mod),
      visible_reply: SystemsRuntime.get_env(:salix_agent, :visible_reply_mod),
      job_timeout: SystemsRuntime.get_env(:salix_agent, :dependency_job_timeout_ms)
    }

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(Mock)
    SystemsRuntime.put_env(:salix_agent, :llm, RecordingLLM)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, RecordingIMProvider)
    SystemsRuntime.put_env(:salix_agent, :visible_reply_mod, TestVisibleReply)
    SystemsRuntime.PersistentTerm.put(@owner_key, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.PersistentTerm.erase(@owner_key)
      SystemsRuntime.PersistentTerm.erase({__MODULE__, :refuses})
      SystemsRuntime.PersistentTerm.erase({__MODULE__, :lost})
      restore(:salix_store, :s3_backend, previous.s3)
      restore(:salix_agent, :llm, previous.llm)
      restore(:salix_agent, :im_provider_mod, previous.im)
      restore(:salix_agent, :visible_reply_mod, previous.visible_reply)
      restore(:salix_agent, :dependency_job_timeout_ms, previous.job_timeout)
    end)

    agent = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent)
    {:ok, agent: agent}
  end

  test "a Worker that keeps answering with nothing never ends a request on its own response, then reports to its Task",
       %{agent: agent} do
    empty = {:assistant, "", [], %{"chat_message_extra" => %{"reasoning" => "thinking only"}}}
    Mock.script(List.duplicate(empty, 6))
    count_interruptions()

    deliver_task_message(agent)
    run(agent)

    requests = llm_requests()
    assert length(requests) >= 2

    # The provider sees the runtime's message last, never the model's own response.
    for messages <- requests do
      last = messages |> SalixLlm.ConvertOpenAI.to_chat() |> List.last()
      refute last["role"] == "assistant", inspect(last)
    end

    assert [{"internal", "internal.send_message", %{"params" => params}}] = im_calls(agent)
    assert params["conversation_id"] == @task
    assert [%{"type" => "text", "text" => text}] = params["content"]
    assert text =~ "I stopped without a result"
    # The stop is counted as the Worker's, by why the runtime ended it.
    assert_received {:interrupted, %{kind: :worker, reason: :guard_parked}}
  end

  test "a Worker that already replied to its Task before hitting the runaway guard does not send a failure report",
       %{agent: agent} do
    reply_call = %{
      id: "call_reply_1",
      name: "call",
      args: %{
        "tool" => "im_api.internal.send_message",
        "params" => %{
          "connect_id" => "internal",
          "conversation_id" => @task,
          "content" => [%{"type" => "text", "text" => "Got it, crossed off those items."}]
        }
      }
    }

    plain = {:assistant, "All set.", []}
    Mock.script([{:assistant, "", [reply_call]} | List.duplicate(plain, 6)])
    count_interruptions()

    deliver_task_message(agent)
    run(agent)

    assert [{"internal", "internal.send_message", %{"params" => params}}] = im_calls(agent)
    assert params["conversation_id"] == @task
    assert [%{"type" => "text", "text" => "Got it, crossed off those items."}] = params["content"]
    refute_received {:interrupted, _}
  end

  test "a Worker that sent only a milestone before hitting the runaway guard still reports to its Task",
       %{agent: agent} do
    milestone_call = %{
      id: "call_milestone_1",
      name: "call",
      args: %{
        "tool" => "im_api.internal.send_message",
        "params" => %{
          "connect_id" => "internal",
          "conversation_id" => @task,
          "content" => [%{"type" => "milestone", "title" => "Checked recent messages"}]
        }
      }
    }

    empty = {:assistant, "", [], %{"chat_message_extra" => %{"reasoning" => "thinking only"}}}
    Mock.script([{:assistant, "", [milestone_call]} | List.duplicate(empty, 6)])
    count_interruptions()

    deliver_task_message(agent)
    run(agent)

    assert [
             {"internal", "internal.send_message", %{"params" => first_params}},
             {"internal", "internal.send_message", %{"params" => second_params}}
           ] = im_calls(agent)

    assert [%{"type" => "milestone", "title" => "Checked recent messages"}] =
             first_params["content"]

    assert [%{"type" => "text", "text" => report_text}] = second_params["content"]
    assert report_text =~ "I stopped without a result"
    assert_received {:interrupted, %{kind: :worker, reason: :guard_parked}}
  end

  test "a Worker whose Task send failed before hitting the runaway guard still reports to its Task",
       %{agent: agent} do
    session =
      SalixAgent.InternalSession.open(%{
        agent_id: agent,
        session_id: @session_id,
        messages: [
          %{
            id: 1,
            role: "user",
            content: "check status",
            source_message_id: @encoded_source,
            trusted_origin: %{
              "provider" => "internal",
              "conversation_kind" => "agent_task",
              "conversation_id" => @task,
              "message_id" => @source_message_id,
              "source_actor_type" => "user"
            }
          },
          %{
            id: 2,
            role: "assistant",
            content: "",
            tool_calls: [
              %{
                "id" => "call_failed_reply_1",
                "name" => "call",
                "args" => %{
                  "tool" => "im_api.internal.send_message",
                  "params" => %{
                    "connect_id" => "internal",
                    "conversation_id" => @task,
                    "content" => [%{"type" => "text", "text" => "Attempted reply"}]
                  }
                }
              }
            ]
          },
          %{
            id: 3,
            role: "tool",
            tool_call_id: "call_failed_reply_1",
            tool_name: "im_api.internal.send_message",
            status: "async_running",
            content: ~s({"status":"running"})
          },
          %{
            id: 4,
            role: "runtime",
            type: "tool_call_completed",
            source_refs: %{
              "tool_call_id" => "call_failed_reply_1",
              "tool_name" => "im_api.internal.send_message",
              "status" => "error",
              "error_class" => "tool_error",
              "error_message" => "unavailable"
            }
          }
        ]
      })

    {:ok, config} =
      SalixAgent.RoundConfig.build_runtime_session_config(agent, "worker", %{
        platform: nil,
        session_context: session
      })

    count_interruptions()

    assert :sent =
             SalixAgent.WorkerTaskFailureReport.maybe_send(
               session,
               config,
               %{agent_id: agent, session_id: @session_id},
               [@encoded_source],
               :guard,
               %{"guard" => "runaway_guard_parked"}
             )

    assert [{"internal", "internal.send_message", %{"params" => params}}] = im_calls(agent)
    assert [%{"type" => "text", "text" => text}] = params["content"]
    assert text =~ "I stopped without a result"
    assert_received {:interrupted, %{kind: :worker, reason: :guard_parked}}
  end

  test "a tool-loop guard after an interim Task message still reports to its Task",
       %{agent: agent} do
    session =
      SalixAgent.InternalSession.open(%{
        agent_id: agent,
        session_id: @session_id,
        messages: [
          %{
            id: 1,
            role: "user",
            content: "check status",
            source_message_id: @encoded_source,
            trusted_origin: %{
              "provider" => "internal",
              "conversation_kind" => "agent_task",
              "conversation_id" => @task,
              "message_id" => @source_message_id,
              "source_actor_type" => "user"
            }
          },
          %{
            id: 2,
            role: "assistant",
            content: "",
            tool_calls: [
              %{
                "id" => "call_interim_1",
                "name" => "im_api.internal.send_message",
                "args" => %{
                  "connect_id" => "internal",
                  "conversation_id" => @task,
                  "content" => [%{"type" => "text", "text" => "Checking now."}]
                }
              }
            ]
          },
          %{
            id: 3,
            role: "tool",
            tool_call_id: "call_interim_1",
            tool_name: "im_api.internal.send_message",
            status: "completed",
            content: ~s({"ok":true})
          }
        ]
      })

    {:ok, config} =
      SalixAgent.RoundConfig.build_runtime_session_config(agent, "worker", %{
        platform: nil,
        session_context: session
      })

    assert :sent =
             SalixAgent.WorkerTaskFailureReport.maybe_send(
               session,
               config,
               %{agent_id: agent, session_id: @session_id},
               [@encoded_source],
               :guard,
               %{"guard" => "repeated_tool_result_parked"}
             )

    assert [{"internal", "internal.send_message", %{"params" => params}}] = im_calls(agent)
    assert [%{"type" => "text", "text" => text}] = params["content"]
    assert text =~ "I stopped without a result"
  end

  # A model call that the request time limit kills has no round that reports
  # a model failure. Each such call takes the whole limit, and the Worker
  # stops after the third and reports to its Task.
  test "a Worker whose model never answers reports to its Task", %{agent: agent} do
    SystemsRuntime.PersistentTerm.put({__MODULE__, :lost}, :silent)
    SystemsRuntime.put_env(:salix_agent, :dependency_job_timeout_ms, %{llm: @llm_limit_ms})
    count_interruptions()
    started = SystemsClock.monotonic_time(:millisecond)

    deliver_task_message(agent)

    report = await_final_report(agent)

    expected_min = 3 * @llm_limit_ms + 2 * @recovery_gap_ms

    assert (SystemsClock.monotonic_time(:millisecond) - started) in expected_min..(expected_min +
                                                                                     @llm_limit_ms -
                                                                                     1)

    assert length(llm_requests()) == 3

    assert report =~
             "I stopped without a result: the model service could not continue this request"

    assert report =~ "(the model did not answer in time)"
    assert_received {:interrupted, %{kind: :worker, reason: :model_failed}}
  end

  # GLM at its highest reasoning effort wrote one answer for more than ten
  # minutes (#eval, 2026-11-16). The time limit ended it while it was still
  # streaming, and the report said the model did not answer.
  test "a Worker whose model is still producing output at the time limit reports that",
       %{agent: agent} do
    SystemsRuntime.PersistentTerm.put({__MODULE__, :lost}, :writes)
    SystemsRuntime.put_env(:salix_agent, :dependency_job_timeout_ms, %{llm: @llm_limit_ms})

    deliver_task_message(agent)

    report = await_final_report(agent)

    assert report =~
             "(the model was still producing output (its answer or reasoning) " <>
               "when the time limit for one request ended it)"

    refute report =~ "did not answer in time"
  end

  # A call whose job died is lost for a cause of the runtime's own. The Task
  # gets the report, and the report names no cause.
  test "a Worker whose model call dies reports to its Task without a cause", %{agent: agent} do
    SystemsRuntime.PersistentTerm.put({__MODULE__, :lost}, :dies)

    deliver_task_message(agent)
    run(agent)

    assert [{"internal", "internal.send_message", %{"params" => params}}] = im_calls(agent)
    assert [%{"type" => "text", "text" => text}] = params["content"]
    assert text =~ "the model service could not continue this request. Nothing more"
  end

  # Prod 2026-12-15: three Workers stopped with "LLM provider returned HTTP
  # 200". Their sessions were deleted with their Tasks and the report holds
  # only that message, so nothing said which provider answered or what it sent.
  test "a Worker stopped by a model failure leaves a log line that names the provider and its answer",
       %{agent: agent} do
    :ok =
      :logger.add_handler(:worker_model_stop_test, StopLog, %{
        config: %{owner: SystemsRuntime.Proc.self()}
      })

    on_exit(fn -> :logger.remove_handler(:worker_model_stop_test) end)

    {:error, meta} = SalixAgent.LLM.Error.http("openrouter", 200, String.duplicate("x", 400))

    text = report_for(agent, Map.put(meta, "funding", %{"source" => "platform"}))

    assert text =~ "the model service could not continue this request"
    assert_received {:model_stop_log, log}
    assert log.session_id == @session_id
    assert log.conversation_id == @task
    assert log.group_id == @group_id
    assert log.provider == "openrouter"
    assert log.http_status == 200
    assert log.funding_source == "platform"
    assert log.report == :sent
    assert log.body_bytes == 400
    assert log.body_preview == String.duplicate("x", 300)
  end

  test "a Worker's model stop log names the provider's error type and keeps no credential",
       %{agent: agent} do
    count_interruptions()

    :ok =
      :logger.add_handler(:worker_model_stop_test, StopLog, %{
        config: %{owner: SystemsRuntime.Proc.self()}
      })

    on_exit(fn -> :logger.remove_handler(:worker_model_stop_test) end)

    body =
      Jason.encode!(%{
        "type" => "error",
        "error" => %{
          "type" => "invalid_request_error",
          "message" => "Rejected for Authorization: Bearer sk-live-secret-1"
        }
      })

    {:error, meta} = SalixAgent.LLM.Error.http("anthropic", 400, body)

    report_for(agent, Map.put(meta, "error_class", "invalid_request"))

    assert_received {:model_stop_log, log}
    assert log.model_error_class == "invalid_request"
    refute Map.has_key?(log, :error_class)
    assert log.provider_error_type == "invalid_request_error"
    assert log.provider_error_message =~ "Rejected for"
    refute inspect(log) =~ "sk-live-secret-1"
    assert_received {:interrupted, %{kind: :worker}}
  end

  # Prod 2026-11-18 (HyperShell): the report said only "LLM provider returned
  # HTTP 503", so the Router told people the provider was down and retried a
  # model no Profile served for hours, also with no model, which ran the
  # swarm's default Task model: the same unserved model.
  test "a Worker whose model no Profile serves tells its Task to pick a model agent.models lists",
       %{agent: agent} do
    {:error, meta} =
      SalixAgent.LLM.Error.http("catalog", 503, "no enabled profile serves claude-sonnet-5-5")

    text = report_for(agent, Map.merge(meta, billing_stop("model_unavailable")))

    assert text =~ "model_unavailable: no enabled profile serves claude-sonnet-5-5"
    assert text =~ "im_api.internal.read_conversation"
    assert text =~ "never infer its goal from unrelated messages or notices"
    assert text =~ "agent.models"
    assert text =~ ~s({"kind":"platform","tier":"worker"})
    assert text =~ "default Task model"
    refute text =~ "HTTP 503"
  end

  # 25df, 2026-11-18: only the workspace's API key served the default Task
  # model, which did not allow pay-per-use.
  test "a Worker whose model only API keys serve asks before paying with them", %{agent: agent} do
    {:error, meta} =
      SalixAgent.LLM.Error.http(
        "catalog",
        503,
        "only API keys serve gpt-6.1-sol here, and this model choice does not allow pay-per-use"
      )

    text =
      report_for(
        agent,
        meta
        |> Map.merge(billing_stop("model_unavailable"))
        |> Map.put("pay_per_use_required", true)
      )

    assert text =~ "only API keys serve gpt-6.1-sol here"
    assert text =~ "Ask the requester whether their API key may pay for this Task"
    assert text =~ "allow_paid true"
    assert text =~ "Allow pay-per-use (API keys)"
    refute text =~ "HTTP 503"
  end

  test "a Worker whose own subscription is at its limit names when it resets", %{agent: agent} do
    {:error, meta} = SalixAgent.LLM.Error.http("catalog", 503, "usage limit reached")

    text =
      report_for(
        agent,
        meta
        |> Map.merge(billing_stop("quota_exhausted"))
        |> Map.put("funding", %{"reset_at" => 1_795_000_000})
      )

    assert text =~ "(quota_exhausted"
    assert text =~ "resets at 2026-11-18T11:06:40Z"
    assert text =~ "im_api.internal.read_conversation"
  end

  test "a Worker stopped by Comma credits says neither another model nor a wait helps",
       %{agent: agent} do
    count_interruptions()

    text =
      report_for(agent, %{
        "error_class" => "billing_unavailable",
        "reason" => "insufficient_credits",
        "retryable" => false,
        "message" => "Not enough credits. Add credits and try again."
      })

    assert text =~ "(insufficient_credits)"
    assert text =~ "add credits"
    assert text =~ "Mark this Task failed"
    refute text =~ "resets"
    refute text =~ "refill"
    # Counted apart from a model service that failed: the Workspace cannot pay.
    assert_received {:interrupted, %{kind: :worker, reason: :billing}}
  end

  test "a report the Task did not take is not counted as an interruption the Task was told",
       %{agent: agent} do
    SystemsRuntime.PersistentTerm.put({__MODULE__, :refuses}, true)
    count_interruptions()
    error = %{"error_class" => "billing_unavailable", "reason" => "insufficient_credits"}
    Mock.script(List.duplicate({:error, Map.put(error, "retryable", false)}, 6))

    deliver_task_message(agent)
    run(agent)

    assert [{"internal", "internal.send_message", _}] = im_calls(agent)
    refute_received {:interrupted, _}
  end

  test "an active Loop Task Worker stopped by Comma credits tells the Router to keep the Loop scheduled",
       %{agent: agent} do
    {:ok, loop} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => "ten1_0000000000000000977",
        "group_id" => @group_id,
        "agent_id" => agent,
        "task_conversation_id" => @task,
        "trigger" => %{"every_minutes" => 60}
      })

    {:ok, _active} =
      SalixStore.Loops.update(loop["loop_id"], fn row ->
        {:ok, Map.put(row, "status", "active")}
      end)

    on_exit(fn ->
      SalixAgent.Loops.delete_task_loops(@group_id, @task)
    end)

    text =
      report_for(agent, %{
        "error_class" => "billing_unavailable",
        "reason" => "insufficient_credits",
        "retryable" => false,
        "message" => "Not enough credits. Add credits and try again."
      })

    assert text =~ "(insufficient_credits)"
    assert text =~ "add credits"
    assert text =~ "stays scheduled"
    refute text =~ "Mark this Task failed"
    refute text =~ "Nothing more will happen"
  end

  test "a pending Loop Task Worker stopped by Comma credits warns that the Loop was never created",
       %{agent: agent} do
    {:ok, _loop} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => "ten1_0000000000000000977",
        "group_id" => @group_id,
        "agent_id" => agent,
        "task_conversation_id" => @task,
        "trigger" => %{"every_minutes" => 60}
      })

    on_exit(fn ->
      SalixAgent.Loops.delete_task_loops(@group_id, @task)
    end)

    text =
      report_for(agent, %{
        "error_class" => "billing_unavailable",
        "reason" => "insufficient_credits",
        "retryable" => false,
        "message" => "Not enough credits. Add credits and try again."
      })

    assert text =~ "(insufficient_credits)"
    assert text =~ "still pending (never created)"
    assert text =~ "im_api.internal.send_message"
    refute text =~ "stays scheduled"
  end

  test "a Worker whose subscription needs reauthorization stops retries and names Model & API",
       %{agent: agent} do
    {:error, meta} =
      SalixAgent.LLM.Error.http("claude", 401, "subscription authorization required")

    text =
      report_for(
        agent,
        meta
        |> Map.merge(billing_stop("subscription_authentication_required"))
        |> Map.put("funding", %{"source" => "claude", "profile_id" => "prof_1"})
      )

    assert text =~ "(subscription_authentication_required: subscription authorization required)"
    assert text =~ "This is not a temporary provider failure."
    assert text =~ "reauthorize this subscription in Settings > Model & API"
    assert text =~ "im_api.internal.read_conversation"
    assert text =~ "agent.models"
    assert text =~ "mark this Task failed"
    refute text =~ "HTTP 401"
  end

  test "an active Loop Task Worker whose subscription needs reauthorization keeps the Loop scheduled",
       %{agent: agent} do
    {:ok, loop} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => "ten1_0000000000000000977",
        "group_id" => @group_id,
        "agent_id" => agent,
        "task_conversation_id" => @task,
        "trigger" => %{"every_minutes" => 60}
      })

    {:ok, _active} =
      SalixStore.Loops.update(loop["loop_id"], fn row ->
        {:ok, Map.put(row, "status", "active")}
      end)

    on_exit(fn ->
      SalixAgent.Loops.delete_task_loops(@group_id, @task)
    end)

    {:error, meta} =
      SalixAgent.LLM.Error.http("claude", 401, "subscription authorization required")

    text =
      report_for(
        agent,
        Map.merge(meta, billing_stop("subscription_authentication_required"))
      )

    assert text =~ "(subscription_authentication_required: subscription authorization required)"
    assert text =~ "reauthorize this subscription in Settings > Model & API"
    assert text =~ "stays scheduled"
    refute text =~ "mark this Task failed"
    refute text =~ "Nothing more will happen"
  end

  test "worker_task_failure_detail is attached in tool_context for 429 rate_limit, generic model failure, billing_unavailable, and guard stops",
       %{agent: agent} do
    # 1. 429 rate_limit
    {:error, meta_429} = SalixAgent.LLM.Error.http("openrouter", 429, "rate limited")
    Mock.script(List.duplicate({:error, Map.put(meta_429, "retryable", false)}, 6))
    deliver_task_message(agent)
    run(agent)

    assert [{"internal", "internal.send_message", %{"tool_context" => tc_429}}] = im_calls(agent)
    assert tc_429["worker_task_failure"] == true

    assert %{
             "reason" => "rate_limit",
             "http_status" => 429,
             "cause" => "LLM provider returned HTTP 429"
           } = tc_429["worker_task_failure_detail"]

    # 2. Generic model failure (redacted cause + http_status)
    assert %{
             "reason" => "model_failed",
             "http_status" => 503,
             "cause" => cause_503
           } =
             SalixAgent.WorkerTaskFailureReport.failure_detail(:model, %{
               "status" => 503,
               "message" => "Upstream error Authorization: Bearer sk-live-secret-9"
             })

    refute cause_503 =~ "sk-live-secret-9"

    # 3. Rate limit via category or message containing HTTP 429; avoid substring 429 false positives
    assert %{"reason" => "rate_limit"} =
             SalixAgent.WorkerTaskFailureReport.failure_detail(:model, %{
               "category" => "rate_limit",
               "message" => "Too many requests"
             })

    assert %{"reason" => "rate_limit"} =
             SalixAgent.WorkerTaskFailureReport.failure_detail(:model, %{
               "message" => "LLM provider returned HTTP 429"
             })

    assert %{
             "reason" => "model_failed",
             "http_status" => 503,
             "cause" => "request 14290 failed"
           } ==
             SalixAgent.WorkerTaskFailureReport.failure_detail(:model, %{
               "status" => 503,
               "message" => "request 14290 failed"
             })

    # 3b. Timeout classifications and out-of-range status omission
    assert %{"reason" => "timeout_producing"} =
             SalixAgent.WorkerTaskFailureReport.failure_detail(:model, %{
               "status" => 0,
               "message" =>
                 "the model was still producing output (its answer or reasoning) when the time limit for one request ended it"
             })

    refute Map.has_key?(
             SalixAgent.WorkerTaskFailureReport.failure_detail(:model, %{
               "status" => 999,
               "message" => "the model did not answer in time"
             }),
             "http_status"
           )

    assert %{"reason" => "timeout"} =
             SalixAgent.WorkerTaskFailureReport.failure_detail(:model, %{
               "category" => "timeout",
               "message" => "the model did not answer in time"
             })

    # 4. Billing stops
    assert %{"reason" => "quota_exhausted", "reset_at" => 1_795_000_000} =
             SalixAgent.WorkerTaskFailureReport.failure_detail(:model, %{
               "error_class" => "billing_unavailable",
               "reason" => "quota_exhausted",
               "funding" => %{"reset_at" => 1_795_000_000}
             })

    assert %{"reason" => "model_unavailable", "pay_per_use_required" => true} =
             SalixAgent.WorkerTaskFailureReport.failure_detail(:model, %{
               "error_class" => "billing_unavailable",
               "reason" => "model_unavailable",
               "pay_per_use_required" => true
             })

    assert %{"reason" => "insufficient_credits"} ==
             SalixAgent.WorkerTaskFailureReport.failure_detail(:model, %{
               "error_class" => "billing_unavailable",
               "reason" => "insufficient_credits"
             })

    # 5. Guard stop
    assert %{"reason" => "guard_parked", "guard" => "runaway_guard_parked"} ==
             SalixAgent.WorkerTaskFailureReport.failure_detail(:guard, %{
               "guard" => "runaway_guard_parked"
             })

    assert %{"reason" => "guard_parked"} ==
             SalixAgent.WorkerTaskFailureReport.failure_detail(:guard, nil)
  end

  defp billing_stop(reason),
    do: %{"error_class" => "billing_unavailable", "reason" => reason, "retryable" => false}

  # The one report a Worker sends its Task after the model fails with `error`.
  # Sends this test each `salix.tasks.interrupted.total` event.
  defp count_interruptions do
    handler = "interrupted-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    pid = SystemsRuntime.Proc.self()

    :ok =
      :telemetry.attach(
        handler,
        [:salix, :task, :interrupted],
        fn _event, _measurements, metadata, pid ->
          SystemsRuntime.Proc.send(pid, {:interrupted, metadata})
        end,
        pid
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp report_for(agent, error) do
    Mock.script(List.duplicate({:error, error}, 6))

    deliver_task_message(agent)
    run(agent)

    assert [{"internal", "internal.send_message", %{"params" => params}}] = im_calls(agent)
    assert [%{"type" => "text", "text" => text}] = params["content"]
    text
  end

  defp deliver_task_message(agent) do
    {:ok, _session} =
      SalixAgent.TestSupport.SessionFixture.commit(agent, @session_id, [
        %{"type" => "session_created", "session_id" => @session_id}
      ])

    {:ok, _pid} = Fleet.ensure_started(agent, create: true)

    {:ok, :created} =
      SalixAgent.deliver(
        agent,
        %{
          content: "find the camera's model",
          session_id: @session_id,
          trusted_origin: %{
            "provider" => "internal",
            "conversation_id" => @task,
            "conversation_kind" => "agent_task",
            "message_id" => @source_message_id,
            "participant_id" => "par1_0000000000000000977",
            "source_actor_type" => "agent",
            "agent_group_id" => @group_id
          }
        },
        source_message_id: @encoded_source
      )

    :ok
  end

  # Drive the session until it stops asking for another round.
  defp run(agent, rounds \\ 10) do
    Server.wake(agent)
    Server.info(agent)
    :ok = SalixAgent.TestSupport.await_session_quiet(agent, @session_id)
    {:ok, session} = SalixAgent.InternalSessionStore.read(agent, @session_id)

    if rounds > 0 and SalixAgent.InternalSession.derived_state(session) in [:queued, :active],
      do: run(agent, rounds - 1),
      else: :ok
  end

  # The text of the next message the Worker sends its Task.
  defp await_task_message(agent) do
    SystemsClock.settle(until: fn -> task_message(agent) end, within: @llm_limit_ms + 60_000)
  end

  defp task_message(agent) do
    SystemsRuntime.Proc.receive do
      {:im_provider_call, ^agent, "internal", "internal.send_message", %{"params" => params}} ->
        assert params["conversation_id"] == @task
        assert [%{"type" => "text", "text" => text}] = params["content"]
        text
    after
      0 -> nil
    end
  end

  # The text of the Worker's one message to its Task, sent after its third lost
  # call. After each lost call the recovery sweep starts the idle agent again
  # and wakes it; nothing is sent to the Task before the last.
  defp await_final_report(agent) do
    for _lost_call <- 1..2 do
      SystemsClock.run_for(@llm_limit_ms + @recovery_gap_ms)
      assert task_message(agent) == nil
      {:ok, _pid} = Fleet.ensure_started(agent)
      :ok = Server.wake(agent)
    end

    await_task_message(agent)
  end

  defp llm_requests do
    SystemsRuntime.Proc.receive do
      {:llm, messages} -> [messages | llm_requests()]
    after
      0 -> []
    end
  end

  defp im_calls(agent) do
    SystemsRuntime.Proc.receive do
      {:im_provider_call, ^agent, provider, api, args} ->
        [{provider, api, args} | im_calls(agent)]
    after
      0 -> []
    end
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
