defmodule SalixWeb.GroupTriageIntakeGateTest do
  @moduledoc """
  Stage-1 unified group triage intake gate tests: real `SalixAgent.Decide`
  (Jev) dual-question wire protocol over loopback HTTP, single and multi-message
  debounced batch handling, `self_bot`/`other_bot`/`human` speaker roles across
  Slack/Feishu/Lark/Telegram, exclusion of `team_context`/`team_knowledge`,
  `settlement: "record"` metering, `EventArchive` identity attribution, 12 KiB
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

  test "silences high-confidence ambient_chatter over real Decide wire with record metering and archive identity" do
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
    assert Map.keys(body["questions"]) |> Enum.sort() == ["target_class", "wake_assistant"]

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
    assert meter.settlement == "record"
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
    assert args["state"]["target_message"]["text"] == "Is the release pipeline blocked?"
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
