defmodule SalixWeb.GroupTriageIntakeGateTest do
  @moduledoc """
  Stage-1 unified group triage intake gate tests: real `SalixAgent.Decide`
  (Jev) dual-question wire protocol over loopback HTTP, single and multi-message
  debounced batch handling, `self_bot`/`other_bot`/`human` speaker roles across
  Slack/Feishu/Lark/Telegram, exclusion of `team_context`/`team_knowledge`,
  metering charged to the Group, `EventArchive` identity attribution, 12 KiB
  budget enforcement, and fail-open behavior.
  """

  use SystemsClock.Case, async: false

  alias SalixAgent.Decide
  alias SalixWeb.GroupTriageIntakeGate

  @agent "agt1_2092243300810489856_2092243300810489857_2092243300810489858"

  defmodule Recorder do
    @moduledoc false
    @behaviour SalixAgent.EventArchive

    @impl true
    def record(fact) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_agent, :archive_test_pid),
        {:archived, fact}
      )

      :ok
    end
  end

  defmodule FakeGroups do
    @moduledoc false
    def get(_group_id, _tenant_id) do
      {:ok,
       %{
         "billing_owner" => %{
           "surface" => "bft",
           "billing_account_id" => "ba_group_triage_host_1",
           "product_owner_type" => "organization",
           "product_owner_id" => "org_1"
         }
       }}
    end
  end

  defmodule RaisingGroups do
    @moduledoc false
    def get(_group_id, _tenant_id), do: raise("groups lookup failed")
  end

  defmodule CaptureMetering do
    @moduledoc false

    def before_llm_call(req) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_agent, :gate_test_pid),
        {:meter_before, req}
      )

      :ok
    end

    def after_llm_call(_fact), do: :ok
  end

  defmodule FakeJevPlug do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(pid), do: pid

    @impl true
    def call(conn, pid) do
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      SystemsRuntime.Proc.send(
        pid,
        {:jev_wire_request, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"),
         body}
      )

      case SystemsRuntime.get_env(:salix_agent, :gate_jev_response) do
        {:status, status, resp_body} ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(status, resp_body)

        %{} = resp_map ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(resp_map))
      end
    end
  end

  setup do
    previous =
      for key <- [:event_archive_mod, :llm_metering_mod, :decide],
          do: {key, SystemsRuntime.get_env(:salix_agent, key)}

    base = SalixIM.TestSupport.BanditServer.serve_plug!(FakeJevPlug, SystemsRuntime.Proc.self())
    endpoint = base <> "/v1/systemone"

    json = %{
      "decide" => %{
        "endpoint" => endpoint,
        "api_key" => "test-jev-key",
        "model" => "jev-1.13.0",
        "provider" => "typesafe"
      }
    }

    for {:salix_agent, :decide, config} <- SalixStore.ConfigJson.app_env(json) do
      SystemsRuntime.put_env(:salix_agent, :decide, config)
    end

    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, Recorder)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, CaptureMetering)
    SystemsRuntime.put_env(:salix_agent, :archive_test_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :gate_test_pid, SystemsRuntime.Proc.self())
    SalixAgent.EventArchive.Accumulator.create_table()

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> SystemsRuntime.delete_env(:salix_agent, key)
        {key, value} -> SystemsRuntime.put_env(:salix_agent, key, value)
      end)

      SystemsRuntime.delete_env(:salix_agent, :archive_test_pid)
      SystemsRuntime.delete_env(:salix_agent, :gate_test_pid)
      SystemsRuntime.delete_env(:salix_agent, :gate_jev_response)
    end)

    :ok
  end

  test "silences high-confidence ambient_chatter over real Decide wire charged to the Group, with archive identity" do
    SystemsRuntime.put_env(
      :salix_agent,
      :gate_jev_response,
      jev_dual_response(
        "ambient_chatter",
        %{
          "ambient_chatter" => 0.91,
          "peer_coordination" => 0.02,
          "other_bot_exchange" => 0.03,
          "actionable_signal" => 0.04
        },
        "no_wake",
        %{"no_wake" => 0.94, "wake" => 0.06}
      )
    )

    batch_id = "gtb_chatter_01"
    identity = identity(batch_id)

    request = %{
      "provider" => "slack",
      "chat_name" => "eng-general",
      "in_thread" => true,
      "target_message_id" => "1700000002.000100",
      "messages" => [
        %{
          "message_id" => "1700000002.000100",
          "sender_id" => "U0LIN",
          "sender_name" => "Lin",
          "text" => "haha nice, thanks!",
          "sent_at_ms" => 1_700_000_002_000
        }
      ],
      "recent_context" => [
        %{
          "message_id" => "1700000000.000100",
          "sender_name" => "DeployBot",
          "speaker_role" => "other_bot",
          "text" => "Staging deploy finished",
          "sent_at_ms" => 1_700_000_000_000
        },
        %{
          "message_id" => "1700000001.000100",
          "sender_name" => "Comma",
          "speaker_role" => "self_bot",
          "text" => "All checks passed",
          "sent_at_ms" => 1_700_000_001_000
        }
      ],
      "team_context" => %{"name" => "Secret Team", "description" => "Confidential"},
      "team_knowledge" => [%{"subject" => "secret", "value" => "never leak"}]
    }

    assert {:silence, "ambient_chatter"} =
             GroupTriageIntakeGate.evaluate(request, identity, groups_mod: FakeGroups)

    assert_received {:jev_wire_request, "/v1/systemone", ["Bearer test-jev-key"], body}
    assert body["model"] == "jev-1.13.0"
    assert :ok = Decide.validate(Map.delete(body, "model"))

    assert Map.keys(body["questions"]) |> Enum.sort() == [
             "durable_memory",
             "target_class",
             "wake_assistant"
           ]

    state = body["state"]
    refute Map.has_key?(state, "team_context")
    refute Map.has_key?(state, "team_knowledge")

    assert state["target_message"] == %{
             "speaker_role" => "human",
             "sender_name" => "Lin",
             "text" => "haha nice, thanks!",
             "has_attachments" => false
           }

    assert state["conversation_signals"] == %{
             "provider" => "slack",
             "target_speaker_role" => "human",
             "self_bot_in_context" => true,
             "other_bot_in_context" => true,
             "last_prior_speaker_role" => "self_bot"
           }

    assert_received {:meter_before, meter}
    assert meter.entrypoint == "group_triage_gate"
    assert meter.actor_type == "system"
    refute Map.get(meter, :settlement) == "record"
    assert meter.billing_context["billing_account_id"] == "ba_group_triage_host_1"

    assert_received {:archived, req_fact}
    assert_received {:archived, resp_fact}

    for fact <- [req_fact, resp_fact] do
      assert fact.agent_id == @agent
      assert fact.session_id == "group_triage_gate:" <> batch_id
      assert fact.round_id == batch_id
      assert fact.tenant_id == identity.tenant_id
    end

    assert req_fact.boundary == :llm_request
    assert resp_fact.boundary == :llm_response
  end

  test "maps peer_coordination and other_bot_exchange to no_useful_addition when both thresholds pass" do
    for class <- ["peer_coordination", "other_bot_exchange"] do
      probs =
        %{
          "ambient_chatter" => 0.01,
          "peer_coordination" => 0.01,
          "other_bot_exchange" => 0.01,
          "actionable_signal" => 0.10
        }
        |> Map.put(class, 0.88)

      SystemsRuntime.put_env(
        :salix_agent,
        :gate_jev_response,
        jev_dual_response(
          class,
          probs,
          "no_wake",
          %{"no_wake" => 0.85, "wake" => 0.15}
        )
      )

      assert {:silence, "no_useful_addition"} =
               GroupTriageIntakeGate.evaluate(base_request("feishu"), identity("gtb_#{class}"),
                 groups_mod: RaisingGroups
               )
    end
  end

  test "fails open to :investigate on sub-threshold, disagreement, actionable_signal, or wake" do
    cases = [
      # non_actionable_bp = 7500 < 8000
      jev_dual_response(
        "ambient_chatter",
        %{
          "ambient_chatter" => 0.70,
          "peer_coordination" => 0.03,
          "other_bot_exchange" => 0.02,
          "actionable_signal" => 0.25
        },
        "no_wake",
        %{"no_wake" => 0.95, "wake" => 0.05}
      ),
      # no_wake_bp = 7900 < 8000
      jev_dual_response(
        "ambient_chatter",
        %{
          "ambient_chatter" => 0.91,
          "peer_coordination" => 0.02,
          "other_bot_exchange" => 0.02,
          "actionable_signal" => 0.05
        },
        "no_wake",
        %{"no_wake" => 0.79, "wake" => 0.21}
      ),
      # Disagreement: non-actionable class but wake_assistant says wake
      jev_dual_response(
        "ambient_chatter",
        %{
          "ambient_chatter" => 0.88,
          "peer_coordination" => 0.02,
          "other_bot_exchange" => 0.02,
          "actionable_signal" => 0.08
        },
        "wake",
        %{"no_wake" => 0.10, "wake" => 0.90}
      ),
      # Actionable signal even with high no_wake
      jev_dual_response(
        "actionable_signal",
        %{
          "ambient_chatter" => 0.04,
          "peer_coordination" => 0.03,
          "other_bot_exchange" => 0.03,
          "actionable_signal" => 0.90
        },
        "no_wake",
        %{"no_wake" => 0.90, "wake" => 0.10}
      )
    ]

    for {resp, idx} <- Enum.with_index(cases, 1) do
      SystemsRuntime.put_env(:salix_agent, :gate_jev_response, resp)

      assert :investigate ==
               GroupTriageIntakeGate.evaluate(base_request("lark"), identity("gtb_open_#{idx}"),
                 groups_mod: FakeGroups
               )
    end
  end

  test "multi-message debounce batch joins all messages chronologically with message_count" do
    request = %{
      "provider" => "feishu",
      "messages" => [
        %{"sender_id" => "ou_1", "sender_name" => "Lin", "text" => "prod API returning 502?"},
        %{"sender_id" => "ou_2", "sender_name" => "Mei", "text" => "谢谢"}
      ],
      "recent_context" => []
    }

    payload = GroupTriageIntakeGate.build_payload(request)
    target = payload["target_message"]

    assert target["message_count"] == 2
    assert target["speaker_role"] == "human"
    assert target["text"] == "[Lin]: prod API returning 502?\n[Mei]: 谢谢"
  end

  test "preserves head+tail for long single messages and splits budget evenly across multi-message batches" do
    long_single =
      "START_CONTEXT " <>
        String.duplicate("filler log line ", 120) <>
        " FINAL_QUESTION: why is prod 502?"

    single_payload =
      GroupTriageIntakeGate.build_payload(%{
        "provider" => "slack",
        "messages" => [%{"sender_id" => "U0LIN", "sender_name" => "Lin", "text" => long_single}],
        "recent_context" => []
      })

    single_text = single_payload["target_message"]["text"]
    assert byte_size(single_text) <= 1_200
    assert single_text =~ "START_CONTEXT"
    assert single_text =~ "\n…\n"
    assert single_text =~ "FINAL_QUESTION: why is prod 502?"

    huge_first = "BIG_LOG " <> String.duplicate("x", 2_500) <> " END_LOG"

    batch_payload =
      GroupTriageIntakeGate.build_payload(%{
        "provider" => "slack",
        "messages" => [
          %{"sender_id" => "U0LIN", "sender_name" => "Lin", "text" => huge_first},
          %{
            "sender_id" => "U0MEI",
            "sender_name" => "Mei",
            "text" => "Can you check why staging is down?"
          }
        ],
        "recent_context" => []
      })

    batch_text = batch_payload["target_message"]["text"]
    assert batch_payload["target_message"]["message_count"] == 2
    assert byte_size(batch_text) <= 2_400
    assert batch_text =~ "BIG_LOG"
    assert batch_text =~ "[Mei]: Can you check why staging is down?"
  end

  test "speaker roles recognize Slack bot IDs, app sender_type, explicit speaker_role, and connect_bot_ids" do
    # Slack non-U/W sender_id -> other_bot
    slack_payload =
      GroupTriageIntakeGate.build_payload(%{
        "provider" => "slack",
        "messages" => [
          %{"sender_id" => "B0ALERT99", "sender_name" => "AlertBot", "text" => "CPU > 95%"}
        ],
        "recent_context" => [
          %{"sender_name" => "Me", "speaker_role" => "self_bot", "text" => "Checking"},
          %{"sender_name" => "Human", "text" => "Got it"}
        ]
      })

    assert slack_payload["target_message"]["speaker_role"] == "other_bot"
    assert slack_payload["conversation_signals"]["target_speaker_role"] == "other_bot"
    assert slack_payload["conversation_signals"]["self_bot_in_context"] == true
    assert slack_payload["conversation_signals"]["last_prior_speaker_role"] == "human"

    # Feishu/Telegram connect_bot_ids -> self_bot
    tg_payload =
      GroupTriageIntakeGate.build_payload(%{
        "provider" => "telegram",
        "connect_bot_ids" => ["99887766"],
        "messages" => [%{"sender_id" => "12345", "sender_name" => "Lin", "text" => "ok"}],
        "recent_context" => [
          %{"sender_id" => "99887766", "sender_name" => "CommaBot", "text" => "Should I merge?"}
        ]
      })

    assert tg_payload["conversation_signals"]["provider"] == "telegram"
    assert tg_payload["conversation_signals"]["self_bot_in_context"] == true
    assert tg_payload["conversation_signals"]["last_prior_speaker_role"] == "self_bot"
  end

  test "trims oversized prior_context to fit 12 KiB budget without dropping target_message" do
    huge_context =
      for idx <- 1..12 do
        %{
          "sender_name" => "User#{idx}",
          "text" => String.duplicate("context-line-#{idx}-", 60)
        }
      end

    request = %{
      "provider" => "slack",
      "messages" => [
        %{
          "sender_id" => "U0LIN",
          "sender_name" => "Lin",
          "text" => "Is the release pipeline blocked?"
        }
      ],
      "recent_context" => huge_context
    }

    args = GroupTriageIntakeGate.build_decide_args(request)
    assert byte_size(Jason.encode!(args)) <= 12 * 1024
    assert :ok = Decide.validate(args)

    assert Map.keys(args["questions"]) |> Enum.sort() == [
             "durable_memory",
             "target_class",
             "wake_assistant"
           ]

    assert args["state"]["target_message"]["text"] == "Is the release pipeline blocked?"
  end

  test "durable_memory?: false trims oversized prior_context against the 2-question budget without over-trimming for durable_memory" do
    # JSON-escaped quotes double byte size on the wire, so 8 prior_context items
    # plus a 2-message target_message push even the 2-question payload past 12 KiB.
    # Because durable_memory adds ~950 B, 2-question mode must trim less context
    # than 3-question mode while both stay strictly <= 12 KiB.
    max_context =
      for idx <- 1..8 do
        %{
          "sender_name" => String.duplicate("\"", 100) <> "#{idx}",
          "text" => String.duplicate("\"", 400)
        }
      end

    request = %{
      "provider" => "slack",
      "messages" => [
        %{
          "sender_id" => "U0LIN",
          "sender_name" => "Lin",
          "text" => String.duplicate("\"", 1_100)
        },
        %{
          "sender_id" => "U0MEI",
          "sender_name" => "Mei",
          "text" => String.duplicate("\"", 1_100)
        }
      ],
      "recent_context" => max_context
    }

    three_q = GroupTriageIntakeGate.build_decide_args(request)
    two_q = GroupTriageIntakeGate.build_decide_args(request, durable_memory?: false)

    assert byte_size(Jason.encode!(three_q)) <= 12 * 1024
    assert byte_size(Jason.encode!(two_q)) <= 12 * 1024
    assert :ok = Decide.validate(three_q)
    assert :ok = Decide.validate(two_q)

    assert Map.keys(three_q["questions"]) |> Enum.sort() == [
             "durable_memory",
             "target_class",
             "wake_assistant"
           ]

    assert Map.keys(two_q["questions"]) |> Enum.sort() == ["target_class", "wake_assistant"]

    three_q_ctx = Map.get(three_q["state"], "prior_context", [])
    two_q_ctx = Map.get(two_q["state"], "prior_context", [])

    # Both modes had to trim from 8 items, and 2-question mode retains strictly more context.
    assert length(two_q_ctx) < 8
    assert length(two_q_ctx) > length(three_q_ctx)
  end

  test "durable_memory third question matrix: capture, sub-threshold, missing fail-open, and operator 2-question mode" do
    peer_probs = %{
      "ambient_chatter" => 0.02,
      "peer_coordination" => 0.90,
      "other_bot_exchange" => 0.03,
      "actionable_signal" => 0.05
    }

    no_wake_probs = %{"no_wake" => 0.92, "wake" => 0.08}

    # 1. peer_coordination + no_wake + durable_memory: "capture" -> :investigate
    SystemsRuntime.put_env(
      :salix_agent,
      :gate_jev_response,
      jev_triple_response(
        "peer_coordination",
        peer_probs,
        "no_wake",
        no_wake_probs,
        "capture",
        %{"none" => 0.12, "capture" => 0.88}
      )
    )

    assert :investigate ==
             GroupTriageIntakeGate.evaluate(base_request("slack"), identity("gtb_mem_cap"),
               groups_mod: FakeGroups
             )

    # 2. durable_memory: "none" below threshold (0.79 < 0.80) -> :investigate
    SystemsRuntime.put_env(
      :salix_agent,
      :gate_jev_response,
      jev_triple_response(
        "peer_coordination",
        peer_probs,
        "no_wake",
        no_wake_probs,
        "none",
        %{"none" => 0.79, "capture" => 0.21}
      )
    )

    assert :investigate ==
             GroupTriageIntakeGate.evaluate(base_request("slack"), identity("gtb_mem_low"),
               groups_mod: FakeGroups
             )

    # 3. Missing durable_memory answer on non-operator -> fail-open :investigate
    SystemsRuntime.put_env(
      :salix_agent,
      :gate_jev_response,
      jev_dual_response_only("peer_coordination", peer_probs, "no_wake", no_wake_probs)
    )

    assert :investigate ==
             GroupTriageIntakeGate.evaluate(base_request("slack"), identity("gtb_mem_miss"),
               groups_mod: FakeGroups
             )

    # 4. durable_memory?: false sends only the original 2 questions and silences without durable_memory
    assert {:silence, "no_useful_addition"} ==
             GroupTriageIntakeGate.evaluate(base_request("slack"), identity("gtb_op_2q"),
               groups_mod: FakeGroups,
               durable_memory?: false
             )

    assert_received {:jev_wire_request, "/v1/systemone", _, _}
    assert_received {:jev_wire_request, "/v1/systemone", _, _}
    assert_received {:jev_wire_request, "/v1/systemone", _, _}
    assert_received {:jev_wire_request, "/v1/systemone", _, op_body}
    assert Map.keys(op_body["questions"]) |> Enum.sort() == ["target_class", "wake_assistant"]
    assert :ok = Decide.validate(Map.delete(op_body, "model"))
  end

  test "thread intake gate preserves root plus newest 7 replies and trims oldest non-root first under 12 KiB budget" do
    root_ts = "1700000000.000100"

    root_msg = %{
      "message_id" => root_ts,
      "sender_name" => "Alice",
      "text" => "ROOT_INCIDENT: prod checkout 502 spike " <> String.duplicate("r", 300)
    }

    replies =
      for idx <- 1..12 do
        %{
          "message_id" => "170000000#{idx}.000100",
          "sender_name" => "User#{idx}",
          "text" => "reply-#{idx} " <> String.duplicate("context-body-", 30)
        }
      end

    request = %{
      "provider" => "slack",
      "in_thread" => true,
      "thread_key" => root_ts,
      "messages" => [
        %{"sender_id" => "U_ALICE", "sender_name" => "Alice", "text" => "any update?"}
      ],
      "recent_context" => [root_msg | replies]
    }

    payload = GroupTriageIntakeGate.build_payload(request)
    prior = payload["prior_context"]
    assert length(prior) == 8
    assert hd(prior)["text"] =~ "ROOT_INCIDENT"
    assert List.last(prior)["text"] =~ "reply-12"
    assert Enum.at(prior, 1)["text"] =~ "reply-6"

    # Under 12 KiB budget trimming: oldest non-root messages are dropped before root.
    big_attachments =
      for a <- 1..4 do
        %{"name" => "artifact-#{a}-" <> String.duplicate("a", 110), "kind" => "text"}
      end

    huge_target_request =
      put_in(
        request,
        ["messages"],
        [
          %{
            "sender_id" => "U_ALICE",
            "sender_name" => "Alice",
            "text" => "BIG_TARGET_1 " <> String.duplicate("\"", 800),
            "file_attachments" => big_attachments
          },
          %{
            "sender_id" => "U_BOB",
            "sender_name" => "Bob",
            "text" => "BIG_TARGET_2 " <> String.duplicate("\"", 800)
          }
        ]
      )
      |> Map.put(
        "recent_context",
        [
          %{
            root_msg
            | "text" => "ROOT_INCIDENT " <> String.duplicate("\"", 260)
          }
          |> Map.put("file_attachments", big_attachments)
          | for idx <- 1..12 do
              %{
                "message_id" => "170000000#{idx}.000100",
                "sender_name" => "User#{idx}",
                "text" => "reply-#{idx} " <> String.duplicate("\"", 260),
                "file_attachments" => big_attachments
              }
            end
        ]
      )

    args = GroupTriageIntakeGate.build_decide_args(huge_target_request)
    assert byte_size(Jason.encode!(args)) <= 12 * 1024
    assert :ok = Decide.validate(args)

    assert Map.keys(args["questions"]) |> Enum.sort() == [
             "durable_memory",
             "target_class",
             "wake_assistant"
           ]

    trimmed_prior = args["state"]["prior_context"]
    assert length(trimmed_prior) < 8
    assert hd(trimmed_prior)["text"] =~ "ROOT_INCIDENT"
    assert List.last(trimmed_prior)["text"] =~ "reply-12"

    # Operator 2-question mode also preserves root and fits strictly within 12 KiB.
    op_args = GroupTriageIntakeGate.build_decide_args(huge_target_request, durable_memory?: false)
    assert byte_size(Jason.encode!(op_args)) <= 12 * 1024
    assert :ok = Decide.validate(op_args)
    assert Map.keys(op_args["questions"]) |> Enum.sort() == ["target_class", "wake_assistant"]
    op_prior = op_args["state"]["prior_context"]
    assert hd(op_prior)["text"] =~ "ROOT_INCIDENT"
    assert List.last(op_prior)["text"] =~ "reply-12"
    assert length(op_prior) >= length(trimmed_prior)

    # Trimming a self_bot/other_bot message from prior_context recomputes conversation_signals.
    trimmed_bot_request =
      Map.put(
        huge_target_request,
        "recent_context",
        [
          %{
            root_msg
            | "text" => "ROOT_INCIDENT " <> String.duplicate("\"", 380)
          }
          |> Map.put("file_attachments", big_attachments),
          %{
            "message_id" => "1700000001.000100",
            "sender_name" => "Comma",
            "speaker_role" => "self_bot",
            "text" => "old-self-bot " <> String.duplicate("\"", 380),
            "file_attachments" => big_attachments
          }
          | for idx <- 2..7 do
              %{
                "message_id" => "170000000#{idx}.000100",
                "sender_name" => "User#{idx}",
                "speaker_role" => "human",
                "text" => "reply-#{idx} " <> String.duplicate("\"", 380),
                "file_attachments" => big_attachments
              }
            end
        ]
      )

    synced_args = GroupTriageIntakeGate.build_decide_args(trimmed_bot_request)
    assert byte_size(Jason.encode!(synced_args)) <= 12 * 1024
    synced_prior = synced_args["state"]["prior_context"]
    refute Enum.any?(synced_prior, &(&1["speaker_role"] == "self_bot"))
    assert synced_args["state"]["conversation_signals"]["self_bot_in_context"] == false
    assert synced_args["state"]["conversation_signals"]["last_prior_speaker_role"] == "human"
  end

  test "fails open on missing config, missing identity, HTTP error, or exception" do
    # HTTP 500 error
    SystemsRuntime.put_env(:salix_agent, :gate_jev_response, {:status, 500, "internal error"})

    assert :investigate ==
             GroupTriageIntakeGate.evaluate(base_request("slack"), identity("gtb_err"),
               groups_mod: FakeGroups
             )

    # Missing identity fields
    assert :investigate ==
             GroupTriageIntakeGate.evaluate(base_request("slack"), %{tenant_id: "t1"},
               groups_mod: FakeGroups
             )

    # Missing decide config
    SystemsRuntime.delete_env(:salix_agent, :decide)

    assert :investigate ==
             GroupTriageIntakeGate.evaluate(base_request("slack"), identity("gtb_noconf"),
               groups_mod: FakeGroups
             )

    # Raising decide_mod
    defmodule RaisingDecide do
      def config, do: raise("boom")
    end

    assert :investigate ==
             GroupTriageIntakeGate.evaluate(base_request("slack"), identity("gtb_boom"),
               decide_mod: RaisingDecide,
               groups_mod: FakeGroups
             )
  end

  test "an account that cannot pay ends the batch; a passing model failure does not" do
    defmodule RefusingDecide do
      def config, do: {:ok, %{}}

      def group_triage_intake_gate_call(_args, _ctx, _deadline),
        do: {:error, SystemsRuntime.get_env(:salix_agent, :gate_jev_response)}
    end

    for {error, verdict} <- [
          {"billing_unavailable", :billing_unavailable},
          {"model_failed", :investigate},
          {"timeout", :investigate}
        ] do
      SystemsRuntime.put_env(:salix_agent, :gate_jev_response, error)

      assert verdict ==
               GroupTriageIntakeGate.evaluate(base_request("slack"), identity("gtb_billing"),
                 decide_mod: RefusingDecide,
                 groups_mod: FakeGroups
               )
    end
  end

  defp base_request(provider) do
    %{
      "provider" => provider,
      "messages" => [
        %{"sender_id" => "U0LIN", "sender_name" => "Lin", "text" => "ok thanks"}
      ],
      "recent_context" => []
    }
  end

  defp identity(batch_id) do
    %{
      tenant_id: SalixStore.Ids.tenant_id_from_agent!(@agent),
      group_id: SalixStore.Ids.group_id_from_agent!(@agent),
      agent_id: @agent,
      session_id: "group_triage_gate:" <> batch_id,
      round_id: batch_id
    }
  end

  defp jev_dual_response(class_choice, class_probs, wake_choice, wake_probs) do
    jev_triple_response(
      class_choice,
      class_probs,
      wake_choice,
      wake_probs,
      "none",
      %{"none" => 0.93, "capture" => 0.07}
    )
  end

  defp jev_triple_response(
         class_choice,
         class_probs,
         wake_choice,
         wake_probs,
         memory_choice,
         memory_probs
       ) do
    put_in(
      jev_dual_response_only(class_choice, class_probs, wake_choice, wake_probs),
      ["answers", "durable_memory"],
      %{
        "type" => "choice",
        "choice" => memory_choice,
        "probabilities" => memory_probs,
        "confidence" => Map.get(memory_probs, memory_choice, 0.9)
      }
    )
  end

  defp jev_dual_response_only(class_choice, class_probs, wake_choice, wake_probs) do
    %{
      "model" => "jev-1.13.0",
      "usage" => %{"input_tokens" => 120, "output_tokens" => 12},
      "answers" => %{
        "target_class" => %{
          "type" => "choice",
          "choice" => class_choice,
          "probabilities" => class_probs,
          "confidence" => Map.get(class_probs, class_choice, 0.9)
        },
        "wake_assistant" => %{
          "type" => "choice",
          "choice" => wake_choice,
          "probabilities" => wake_probs,
          "confidence" => Map.get(wake_probs, wake_choice, 0.9)
        }
      }
    }
  end
end
