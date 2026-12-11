defmodule SalixWeb.TriageIntakeGateTest do
  @moduledoc """
  Stage-1 Slack Triage intake gate tests: real `SalixAgent.Decide` (Jev)
  dual-question wire protocol over loopback HTTP, explicit `target_message` vs
  `prior_context`/`after_target_context` isolation, `self_bot`/`other_bot`/`human`
  speaker roles, RAG `team_facts` exclusion, `settlement: "record"` metering,
  `EventArchive` identity attribution, 12 KiB budget enforcement, and
  dual-consensus fail-open behavior.
  """

  use SystemsClock.Case, async: false

  alias SalixAgent.Decide
  alias SalixWeb.TriageIntakeGate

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
           "billing_account_id" => "ba_triage_host_1",
           "product_owner_type" => "organization",
           "product_owner_id" => "org_1"
         }
       }}
    end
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

    server =
      start_supervised!(
        {Bandit,
         plug: {FakeJevPlug, SystemsRuntime.Proc.self()},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    endpoint = "http://127.0.0.1:#{port}/v1/systemone"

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

  test "silences high-confidence chatter over real Decide HTTP wire with isolated target_message, speaker roles, no RAG team_facts, record metering, and archive identity" do
    SystemsRuntime.put_env(
      :salix_agent,
      :gate_jev_response,
      jev_dual_response(
        "ambient_chatter",
        %{
          "ambient_chatter" => 0.90,
          "peer_coordination" => 0.01,
          "other_bot_exchange" => 0.05,
          "actionable_signal" => 0.04
        },
        "no_wake",
        %{"no_wake" => 0.95, "wake" => 0.05}
      )
    )

    identity = identity("snap_chatter_01")

    assert {:silence, "no_actionable_request", explanation,
            %{"provider" => "typesafe", "model" => "jev-1.13.0"}} =
             TriageIntakeGate.evaluate(real_projected_snapshot(), identity,
               groups_mod: FakeGroups
             )

    assert explanation =~ "ambient_chatter"
    assert explanation =~ "non_actionable_bp=9600"
    assert explanation =~ "no_wake_bp=9500"

    assert_received {:jev_wire_request, "/v1/systemone", ["Bearer test-jev-key"], body}
    assert body["model"] == "jev-1.13.0"
    assert :ok = Decide.validate(Map.delete(body, "model"))
    assert Map.keys(body["questions"]) |> Enum.sort() == ["target_class", "wake_assistant"]

    # Target isolation: target_message is separated from prior/after context, RAG team_facts excluded.
    state = body["state"]
    refute Map.has_key?(state, "team_facts")
    refute Map.has_key?(state, "messages")

    target = state["target_message"]
    assert target["source_ref"] == "source://run/s002"
    assert target["speaker_role"] == "human"
    assert target["actor_ref"] == "participant://run/u002"
    assert target["has_attachments"] == true
    assert target["has_links"] == true
    assert target["file_attachments"] == [%{"name" => "shot.png", "kind" => "image"}]
    assert target["observed_reactions"] == [%{"emoji" => "eyes", "count" => 1}]

    [prior1] = state["prior_context"]
    assert prior1["source_ref"] == "source://run/s001"
    assert prior1["speaker_role"] == "other_bot"
    assert prior1["same_thread"] == true
    refute Map.has_key?(prior1, "file_attachments")

    [after1] = state["after_target_context"]
    assert after1["source_ref"] == "source://run/s003"
    assert after1["speaker_role"] == "self_bot"
    assert after1["same_thread"] == false

    assert state["conversation_signals"] == %{
             "target_speaker_role" => "human",
             "self_bot_in_same_thread" => false,
             "other_bot_in_context" => true,
             "last_prior_speaker_role" => "other_bot"
           }

    # Empty FileAttachments catalogue map (%{"items" => [], "total_count" => 0}) must yield has_attachments: false.
    empty_att_snapshot =
      put_in(
        real_projected_snapshot(),
        ["slack_context", "decision_target", "source_ref"],
        "source://run/s001"
      )

    assert get_in(TriageIntakeGate.build_payload(empty_att_snapshot), [
             "target_message",
             "has_attachments"
           ]) == false

    assert_received {:meter_before, meter}
    assert meter.entrypoint == "slack_triage_gate"
    assert meter.actor_type == "system"
    assert meter.settlement == "record"
    assert meter.billing_context["billing_account_id"] == "ba_triage_host_1"

    assert_received {:archived, request}
    assert_received {:archived, response}

    for fact <- [request, response] do
      assert fact.agent_id == @agent
      assert fact.session_id == "slack_triage_gate:snap_chatter_01"
      assert fact.round_id == "gate:snap_chatter_01"
      assert fact.tenant_id == identity.tenant_id
    end

    assert request.boundary == :llm_request
    assert response.boundary == :llm_response
  end

  test "sorts out-of-order messages chronologically by ordinal and isolates target_message from other-thread bot updates" do
    # Reproduces live staging sample where :吃瓜: and another thread's bot progress update arrive together.
    snapshot = %{
      "slack_context" => %{
        "messages" => [
          %{
            "ordinal" => 2,
            "actor_ref" => "participant://run/u001",
            "actor_kind" => "human",
            "thread_ref" => "thread://run/t002",
            "text" => ":吃瓜:",
            "source_ref" => "source://run/s008"
          },
          %{
            "ordinal" => 1,
            "actor_ref" => "participant://run/u002",
            "actor_kind" => "agent",
            "thread_ref" => "thread://run/t001",
            "text" => "进度同步：Wave 1 并行两路推进顺利",
            "source_ref" => "source://run/s007"
          }
        ],
        "decision_target" => %{
          "ordinal" => 2,
          "source_ref" => "source://run/s008",
          "syntactic_addressee" => "none",
          "link_refs" => []
        }
      }
    }

    payload = TriageIntakeGate.build_payload(snapshot)
    assert payload["target_message"]["source_ref"] == "source://run/s008"
    assert payload["target_message"]["text"] == ":吃瓜:"
    assert payload["target_message"]["speaker_role"] == "human"

    assert [
             %{
               "source_ref" => "source://run/s007",
               "ordinal" => 1,
               "speaker_role" => "other_bot",
               "same_thread" => false
             }
           ] = payload["prior_context"]

    refute Map.has_key?(payload, "after_target_context")
    assert payload["conversation_signals"]["self_bot_in_same_thread"] == false
    assert payload["conversation_signals"]["other_bot_in_context"] == true
    assert payload["conversation_signals"]["last_prior_speaker_role"] == "other_bot"
  end

  test "silences other_bot_exchange and peer_coordination as no_actionable_request when both questions agree" do
    SystemsRuntime.put_env(
      :salix_agent,
      :gate_jev_response,
      jev_dual_response(
        "other_bot_exchange",
        %{
          "ambient_chatter" => 0.25,
          "peer_coordination" => 0.02,
          "other_bot_exchange" => 0.65,
          "actionable_signal" => 0.08
        },
        "no_wake",
        %{"no_wake" => 0.91, "wake" => 0.09}
      )
    )

    assert {:silence, "no_actionable_request", other_bot_exp,
            %{"provider" => "typesafe", "model" => "jev-1.13.0"}} =
             TriageIntakeGate.evaluate(real_projected_snapshot(), identity("snap_other_bot_01"),
               groups_mod: FakeGroups
             )

    assert other_bot_exp =~ "other_bot_exchange"
    assert other_bot_exp =~ "non_actionable_bp=9200"

    SystemsRuntime.put_env(
      :salix_agent,
      :gate_jev_response,
      jev_dual_response(
        "peer_coordination",
        %{
          "ambient_chatter" => 0.15,
          "peer_coordination" => 0.68,
          "other_bot_exchange" => 0.05,
          "actionable_signal" => 0.12
        },
        "no_wake",
        %{"no_wake" => 0.85, "wake" => 0.15}
      )
    )

    assert {:silence, "no_actionable_request", peer_exp,
            %{"provider" => "typesafe", "model" => "jev-1.13.0"}} =
             TriageIntakeGate.evaluate(real_projected_snapshot(), identity("snap_peer_01"),
               groups_mod: FakeGroups
             )

    assert peer_exp =~ "peer_coordination"
    assert peer_exp =~ "non_actionable_bp=8800"
  end

  test "fails open to :investigate on question disagreement, sub-threshold probability, actionable_signal, HTTP error, or unconfigured Decide" do
    id = identity("snap_failopen_01")

    # 1. target_class says ambient_chatter but wake_assistant says wake -> fail open
    SystemsRuntime.put_env(
      :salix_agent,
      :gate_jev_response,
      jev_dual_response(
        "ambient_chatter",
        %{
          "ambient_chatter" => 0.85,
          "peer_coordination" => 0.0,
          "other_bot_exchange" => 0.05,
          "actionable_signal" => 0.10
        },
        "wake",
        %{"no_wake" => 0.40, "wake" => 0.60}
      )
    )

    assert :investigate ==
             TriageIntakeGate.evaluate(real_projected_snapshot(), id, groups_mod: FakeGroups)

    # 2. Both say silence/no_wake, but no_wake_bp below threshold -> fail open
    SystemsRuntime.put_env(
      :salix_agent,
      :gate_jev_response,
      jev_dual_response(
        "ambient_chatter",
        %{
          "ambient_chatter" => 0.88,
          "peer_coordination" => 0.0,
          "other_bot_exchange" => 0.04,
          "actionable_signal" => 0.08
        },
        "no_wake",
        %{"no_wake" => 0.72, "wake" => 0.28}
      )
    )

    assert :investigate ==
             TriageIntakeGate.evaluate(real_projected_snapshot(), id,
               groups_mod: FakeGroups,
               silence_threshold_bp: 8_000
             )

    # 3. Explicit actionable_signal -> fail open
    SystemsRuntime.put_env(
      :salix_agent,
      :gate_jev_response,
      jev_dual_response(
        "actionable_signal",
        %{
          "ambient_chatter" => 0.0,
          "peer_coordination" => 0.0,
          "other_bot_exchange" => 0.0,
          "actionable_signal" => 1.0
        },
        "wake",
        %{"no_wake" => 0.0, "wake" => 1.0}
      )
    )

    assert :investigate ==
             TriageIntakeGate.evaluate(real_projected_snapshot(), id, groups_mod: FakeGroups)

    # 4. Upstream HTTP 500 -> fail open
    SystemsRuntime.put_env(:salix_agent, :gate_jev_response, {:status, 500, "boom"})

    assert :investigate ==
             TriageIntakeGate.evaluate(real_projected_snapshot(), id, groups_mod: FakeGroups)

    # 5. Decide unconfigured -> fail open immediately without any fallback LLM call
    SystemsRuntime.put_env(:salix_agent, :decide, [])

    assert :investigate ==
             TriageIntakeGate.evaluate(real_projected_snapshot(), id, groups_mod: FakeGroups)
  end

  test "fits oversized snapshots inside Decide's 12 KiB request budget while preserving target_message" do
    huge_messages =
      for idx <- 1..20 do
        %{
          "ordinal" => idx,
          "actor_ref" => "participant://run/u#{idx}",
          "actor_kind" => "human",
          "thread_ref" =>
            if(rem(idx, 2) == 0, do: "thread://run/t001", else: "thread://run/t002"),
          "message_ref" => "msg://run/m#{idx}",
          "text" => String.duplicate("long ambient slack text ", 60),
          "file_attachments" => %{
            "items" => [%{"name" => String.duplicate("file_", 20), "kind" => "file"}],
            "total_count" => 1,
            "truncated" => false
          },
          "source_ref" => "source://run/s#{idx}",
          "observed_reactions" => [%{"emoji" => "thumbsup", "count" => 3}]
        }
      end

    snapshot = %{
      "slack_context" => %{
        "messages" => huge_messages,
        "decision_target" => %{
          "ordinal" => 20,
          "source_ref" => "source://run/s20",
          "syntactic_addressee" => "none",
          "message_ref" => "msg://run/m20",
          "link_refs" => []
        }
      }
    }

    args = TriageIntakeGate.build_decide_args(snapshot)
    assert :ok = Decide.validate(args)
    assert byte_size(Jason.encode!(args)) <= 12 * 1024
    assert get_in(args, ["state", "target_message", "source_ref"]) == "source://run/s20"
  end

  test "delayed processing keeps an immediate top-level answer in after_target_context ahead of later channel chatter" do
    snapshot = %{
      "slack_context" => %{
        "messages" => [
          %{
            "ordinal" => 1,
            "actor_ref" => "participant://run/u001",
            "actor_kind" => "human",
            "thread_ref" => "thread://run/t001",
            "message_ref" => "msg://run/m001",
            "text" => "Is the deploy broken?",
            "source_ref" => "source://run/s001",
            "observed_reactions" => []
          },
          %{
            "ordinal" => 2,
            "actor_ref" => "participant://run/u002",
            "actor_kind" => "human",
            "thread_ref" => "thread://run/t002",
            "message_ref" => "msg://run/m002",
            "text" => "Already fixed",
            "source_ref" => "source://run/s002",
            "observed_reactions" => []
          },
          %{
            "ordinal" => 3,
            "actor_ref" => "participant://run/u003",
            "actor_kind" => "human",
            "thread_ref" => "thread://run/t003",
            "message_ref" => "msg://run/m003",
            "text" => "Unrelated chatter an hour later",
            "source_ref" => "source://run/s003",
            "observed_reactions" => []
          }
        ],
        "decision_target" => %{
          "source_ref" => "source://run/s001",
          "syntactic_addressee" => "none",
          "link_refs" => []
        }
      }
    }

    payload = TriageIntakeGate.build_payload(snapshot)

    assert [
             %{"text" => "Already fixed", "same_thread" => false},
             %{"text" => "Unrelated chatter an hour later", "same_thread" => false}
           ] = payload["after_target_context"]
  end

  defp jev_dual_response(class_choice, class_probs, wake_choice, wake_probs) do
    %{
      "model" => "jev-1.13.0",
      "answers" => %{
        "target_class" => %{
          "type" => "choice",
          "choice" => class_choice,
          "probabilities" => class_probs,
          "confidence" => Map.fetch!(class_probs, class_choice)
        },
        "wake_assistant" => %{
          "type" => "choice",
          "choice" => wake_choice,
          "probabilities" => wake_probs,
          "confidence" => Map.fetch!(wake_probs, wake_choice)
        }
      },
      "usage" => %{"input_tokens" => 310, "output_tokens" => 24}
    }
  end

  defp identity(tag) do
    %{
      tenant_id: SalixStore.Ids.tenant_id_from_agent!(@agent),
      group_id: SalixStore.Ids.group_id_from_agent!(@agent),
      agent_id: @agent,
      session_id: "slack_triage_gate:" <> tag,
      round_id: "gate:" <> tag
    }
  end

  # Matches the exact projected shape emitted by BridgeForTeams.TriageContext.project_slack_context/4.
  defp real_projected_snapshot do
    %{
      "slack_context" => %{
        "messages" => [
          %{
            "ordinal" => 1,
            "actor_ref" => "principal://run/p001",
            "actor_kind" => "agent",
            "thread_ref" => "thread://run/t001",
            "message_ref" => "msg://run/m001",
            "text" => "PR #6154 CI all green, should I squash?",
            "file_attachments" => %{"items" => [], "total_count" => 0, "truncated" => false},
            "source_ref" => "source://run/s001",
            "observed_reactions" => []
          },
          %{
            "ordinal" => 2,
            "actor_ref" => "participant://run/u002",
            "actor_kind" => "human",
            "thread_ref" => "thread://run/t001",
            "message_ref" => "msg://run/m002",
            "text" => "先这样",
            "file_attachments" => %{
              "items" => [%{"name" => "shot.png", "kind" => "image"}],
              "total_count" => 1,
              "truncated" => false
            },
            "source_ref" => "source://run/s002",
            "observed_reactions" => [%{"emoji" => "eyes", "count" => 1}]
          },
          %{
            "ordinal" => 3,
            "actor_ref" => "principal://run/self",
            "actor_kind" => "agent",
            "thread_ref" => "thread://run/t002",
            "message_ref" => "msg://run/m003",
            "text" => "unrelated self message in another thread",
            "file_attachments" => %{"items" => [], "total_count" => 0, "truncated" => false},
            "source_ref" => "source://run/s003",
            "observed_reactions" => []
          }
        ],
        "source_refs" => ["source://run/s001", "source://run/s002", "source://run/s003"],
        "links" => [%{"link_ref" => "link://run/l001"}],
        "decision_target" => %{
          "ordinal" => 2,
          "source_ref" => "source://run/s002",
          "syntactic_addressee" => "none",
          "message_ref" => "msg://run/m002",
          "link_refs" => ["link://run/l001"]
        },
        "expression_context" => %{"allowed_emojis" => ["eyes", "white_check_mark"]}
      },
      "team_project_memory" => %{
        "facts" => [
          %{
            "kind" => "retained_project_fact",
            "text" => "Cue PR #4310 review request posted with a cc",
            "source_ref" => "source://run/s010"
          },
          %{
            "kind" => "available_investigation_worker",
            "text" => "Task agent",
            "source_ref" => "worker://run/w001"
          }
        ]
      }
    }
  end
end
