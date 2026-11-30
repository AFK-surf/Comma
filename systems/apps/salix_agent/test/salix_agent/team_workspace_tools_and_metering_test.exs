defmodule SalixAgent.TeamWorkspaceToolsAndMeteringTest do
  use ExUnit.Case, async: false

  alias SalixAgent.{BillingAvailability, LLMMetering, SessionActivity, ToolDisclosure, ToolPolicy}
  alias SalixAgent.Tools.CftBridge

  test "BillingAvailability.error/1 passes through exhaustion_scope, derives workspace_id from ba_team_ws_*, and builds funding" do
    err =
      BillingAvailability.error(%{
        reason: "insufficient_credits",
        exhaustion_scope: :team_member_cap,
        billing_account_id: "ba_team_ws_wsp_team_1"
      })

    assert err["error_class"] == "billing_unavailable"
    assert err["reason"] == "insufficient_credits"
    assert err["exhaustion_scope"] == "team_member_cap"
    assert err["workspace_id"] == "wsp_team_1"

    assert err["funding"] == %{
             "exhaustion_scope" => "team_member_cap",
             "workspace_id" => "wsp_team_1"
           }

    assert err["retryable"] == false
    assert err["message"] =~ "organization admin"

    pool_err =
      BillingAvailability.error(%{
        reason: "insufficient_credits",
        exhaustion_scope: :team_pool
      })

    assert pool_err["reason"] == "insufficient_credits"
    assert pool_err["exhaustion_scope"] == "team_pool"
    assert pool_err["message"] =~ "credit pool is exhausted"
  end

  test "SessionActivity projects team workspace exhaustion_scope and workspace_id" do
    projected =
      SessionActivity.project(%{
        "session_id" => "ses_1",
        "status" => "failed",
        "issue" => "insufficient_credits",
        "funding" => %{
          "exhaustion_scope" => "team_member_cap",
          "workspace_id" => "wsp_team_1"
        },
        "updated_at" => 1_700_000_000
      })

    assert projected["state"] == "error"
    assert projected["issue"] == "insufficient_credits"
    assert projected["status"] =~ "monthly team workspace credit limit reached"

    assert projected["issue_detail"] == %{
             "exhaustion_scope" => "team_member_cap",
             "workspace_id" => "wsp_team_1"
           }
  end

  test "Tools.CftBridge fails closed when unconfigured and ToolPolicy gates CFT prompt to team workspaces" do
    prev = SystemsRuntime.get_env(:salix_agent, :cft_bridge_adapter_mod)

    on_exit(fn ->
      if prev,
        do: SystemsRuntime.put_env(:salix_agent, :cft_bridge_adapter_mod, prev),
        else: SystemsRuntime.delete_env(:salix_agent, :cft_bridge_adapter_mod)
    end)

    SystemsRuntime.delete_env(:salix_agent, :cft_bridge_adapter_mod)

    assert_raise RuntimeError, ~r/cft_bridge_unavailable/, fn ->
      CftBridge.swarms(%{}, %{})
    end

    team_disclosure =
      ToolDisclosure.materialize_static("router", :internal, %{
        workspace_kind: "team",
        org_id: "org_1"
      })
      |> Map.put("workspace_kind", "team")
      |> Map.put("org_id", "org_1")

    std_disclosure =
      ToolDisclosure.materialize_static("router", :internal, %{workspace_kind: "standard"})
      |> Map.put("workspace_kind", "standard")

    team_tool_names = Enum.map(team_disclosure["tools"], & &1["name"])
    std_tool_names = Enum.map(std_disclosure["tools"], & &1["name"])

    assert "cft.swarms" in team_tool_names
    assert "cft.send_message" in team_tool_names
    refute "cft.swarms" in std_tool_names
    refute "cft.send_message" in std_tool_names

    team_prompt = ToolPolicy.session_prompt("router", %{}, nil, :internal, team_disclosure, %{})
    std_prompt = ToolPolicy.session_prompt("router", %{}, nil, :internal, std_disclosure, %{})

    assert team_prompt =~ "cft.swarms"
    refute std_prompt =~ "cft.swarms"
  end

  test "LLMMetering.platform_admit/1 and served_by/2 preserve authorized_at and binding_version on platform fallback" do
    authorized_at = ~U[2026-11-27 10:00:00.000000Z]

    defmodule FakePlatformMetering do
      @behaviour SalixAgent.LLMMetering
      def before_llm_call(_fact),
        do: {:ok, %{authorized_at: ~U[2026-11-27 10:00:00.000000Z], binding_version: 11}}

      def after_llm_call(_fact), do: :ok
    end

    prev = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)

    on_exit(fn ->
      if prev,
        do: SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, prev),
        else: SystemsRuntime.delete_env(:salix_agent, :llm_metering_mod)
    end)

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, FakePlatformMetering)

    assert {:ok, decision} = LLMMetering.platform_admit(%{request_id: "req_plat"})
    assert decision.authorized_at == authorized_at
    assert decision.binding_version == 11

    fact =
      LLMMetering.served_by(
        %{request_id: "req_plat", billing_exemption: "free_router_model"},
        %{
          "funding" => %{
            "scope" => "platform",
            "billing" => "deduct",
            "admission_decision" => decision
          }
        }
      )

    refute Map.has_key?(fact, :billing_exemption)
    assert fact.authorized_at == authorized_at
    assert fact.binding_version == 11
    assert fact.settlement == "deduct"
  end

  test "LLMMetering.capture_decision/2 preserves authorized_at and binding_version alongside free_router_model" do
    authorized_at = ~U[2026-11-27 10:00:00.000000Z]

    captured =
      LLMMetering.capture_decision(
        %{request_id: "req_1"},
        {:ok,
         %{
           billing_exemption: "free_router_model",
           authorized_at: authorized_at,
           binding_version: 7
         }}
      )

    assert captured[:billing_exemption] == "free_router_model"
    assert captured[:authorized_at] == authorized_at
    assert captured[:binding_version] == 7

    paid_captured =
      LLMMetering.capture_decision(
        %{request_id: "req_2", billing_exemption: "free_router_model"},
        {:ok, %{authorized_at: authorized_at, binding_version: 9}}
      )

    refute Map.has_key?(paid_captured, :billing_exemption)
    assert paid_captured[:authorized_at] == authorized_at
    assert paid_captured[:binding_version] == 9

    cleared = LLMMetering.capture_decision(paid_captured, :ok)
    refute Map.has_key?(cleared, :authorized_at)
    refute Map.has_key?(cleared, :binding_version)
  end
end
