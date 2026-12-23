defmodule Salix.Bindings.DailyBriefModelTest do
  use SystemsClock.Case, async: false

  alias Salix.Bindings.DailyBriefModel

  setup do
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :daily_brief_test_completion) end)
    :ok
  end

  defp answers(responses) do
    {:ok, agent} = Agent.start_link(fn -> responses end)

    SystemsRuntime.put_env(:salix_web, :daily_brief_test_completion, fn _input ->
      Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)
    end)
  end

  defp response(finish, text, out),
    do:
      {:ok,
       %{
         "choices" => [%{"finish_reason" => finish, "message" => %{"content" => text}}],
         "usage" => %{"prompt_tokens" => 100, "completion_tokens" => out}
       }}

  test "a note cut off at the output limit is written again, and both calls count" do
    answers([response("length", "写到一半", 32_000), response("stop", "完整的简报", 900)])

    assert DailyBriefModel.compose(%{agent_id: "agt", input: %{}}) ==
             {:ok, %{text: "完整的简报", usage: %{input_tokens: 200, output_tokens: 32_900}}}
  end

  test "a note cut off twice is never returned" do
    answers([response("length", "半截", 32_000), response("length", "又半截", 32_000)])

    assert DailyBriefModel.compose(%{agent_id: "agt", input: %{}, view: :team}) ==
             {:error, {:truncated_model_response, %{input_tokens: 200, output_tokens: 64_000}}}
  end

  test "personal steps share an identical two-message prefix for prompt caching" do
    owner = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:salix_web, :daily_brief_test_completion, fn _input, messages ->
      SystemsRuntime.Proc.send(owner, {:messages, messages})
      response("stop", ~s({"items": []}), 20)
    end)

    base = %{
      "previous_brief" => "上期简报",
      "items" => [%{"ref" => "m1", "text" => "进度"}],
      "me" => %{"label" => "@Alice", "names" => ["Alice"]},
      "now" => "2026-11-16T09:00:00+08:00",
      "my_talk" => [%{"where" => "t1", "in" => "#dev", "refs" => "m1"}],
      "closed" => [],
      "issues" => [%{"ref" => "#42", "state" => "merged"}],
      "my_prs" => [],
      "team_brief" => "团队简报",
      "team_knowledge" => [
        %{
          "kind" => "decision",
          "subject" => "发布窗口",
          "value" => "每周二发布",
          "updated_at" => "2026-11-10T08:00:00Z"
        }
      ]
    }

    mine_input = Map.put(base, "followups", [%{"what" => "旧待办", "status" => "open"}])
    compose_input = Map.put(base, "mine", [%{"what" => "新待办", "status" => "open"}])

    cover_input =
      compose_input
      |> Map.put("draft", "初稿")
      |> Map.put("missing", [%{"where" => "t1", "in" => "#dev", "refs" => "m1"}])

    assert {:ok, _} = DailyBriefModel.compose(%{agent_id: "agt", input: mine_input, view: :mine})
    assert {:ok, _} = DailyBriefModel.compose(%{agent_id: "agt", input: compose_input})
    assert {:ok, _} = DailyBriefModel.compose(%{agent_id: "agt", input: cover_input})

    assert_received {:messages, [sys_1, shared_1, step_1]}
    assert_received {:messages, [sys_2, shared_2, step_2]}
    assert_received {:messages, [sys_3, shared_3, step_3]}

    assert sys_1 == sys_2
    assert sys_2 == sys_3
    assert shared_1 == shared_2
    assert shared_2 == shared_3
    assert shared_1["content"] =~ ~s("team_knowledge")
    assert step_1 != step_2
    assert step_2 != step_3
    assert step_1["content"] =~ ~s("followups")
    assert step_2["content"] =~ ~s("mine")
    assert step_3["content"] =~ ~s("draft")
  end

  defmodule AnthropicCapture do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, owner: owner) do
      {:ok, raw, conn} = read_body(conn)
      SystemsRuntime.Proc.send(owner, {:anthropic_body, Jason.decode!(raw)})

      body = %{
        "content" => [%{"type" => "text", "text" => "ok"}],
        "stop_reason" => "end_turn",
        "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
      }

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end
  end

  defmodule PassMeter do
    @behaviour SalixAgent.LLMMetering
    @impl true
    def before_llm_call(_fact), do: :ok
    @impl true
    def after_llm_call(_fact), do: :ok
  end

  test "personal views send 5m cache_control on the shared user prefix over Anthropic, while team view omits it" do
    owner = SystemsRuntime.Proc.self()
    previous_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, PassMeter)

    on_exit(fn ->
      if previous_meter == nil,
        do: SystemsRuntime.delete_env(:salix_agent, :llm_metering_mod),
        else: SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, previous_meter)
    end)

    bandit =
      start_supervised!(
        {Bandit,
         plug: {AnthropicCapture, owner: owner},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]},
        id: :daily_brief_anthropic_capture
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Brief Cache Tenant"})

    {:ok, group} =
      Salix.Control.Groups.create(
        %{
          "name" => "Brief Cache Group",
          "billing_owner" => %{
            "billing_account_id" => "billing-brief",
            "product_owner_type" => "organization",
            "product_owner_id" => "org-brief",
            "charge_policy" => "platform_paid"
          }
        },
        tenant["tenant_id"]
      )

    SalixAgent.TestSupport.configure_platform_tier!(
      "router",
      "http://127.0.0.1:#{port}",
      "claude-sonnet-5-5",
      %{"protocol" => "anthropic"}
    )

    {:ok, agent} =
      SalixAgent.Control.create(
        %{"group_id" => group["group_id"], "name" => "Router", "role" => "router"},
        tenant["tenant_id"]
      )

    {:ok, _} =
      Salix.Control.Groups.update(group["group_id"], %{"router_agent_id" => agent["agent_id"]})

    input = %{"items" => [%{"ref" => "m1", "text" => "update"}]}

    for view <- [:mine, :personal, nil] do
      req =
        if view == nil,
          do: %{agent_id: agent["agent_id"], input: input},
          else: %{agent_id: agent["agent_id"], input: input, view: view}

      assert {:ok, %{text: "ok"}} = DailyBriefModel.compose(req)
      assert_received {:anthropic_body, body}

      assert [
               %{
                 "role" => "user",
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => shared_text,
                     "cache_control" => %{"type" => "ephemeral"}
                   }
                 ]
               },
               %{"role" => "user", "content" => step_text}
             ] = body["messages"]

      assert is_binary(shared_text) and shared_text != ""
      assert is_binary(step_text) and step_text != ""
    end

    assert {:ok, %{text: "ok"}} =
             DailyBriefModel.compose(%{agent_id: agent["agent_id"], input: input, view: :team})

    assert_received {:anthropic_body, team_body}
    assert [%{"role" => "user", "content" => team_content}] = team_body["messages"]
    assert is_binary(team_content)
    refute Jason.encode!(team_body) =~ "cache_control"
  end
end
