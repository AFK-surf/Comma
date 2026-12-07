defmodule SalixAgent.TeamWorkspaceToolsAndMeteringTest do
  use ExUnit.Case, async: false

  alias SalixAgent.{BillingAvailability, LLMMetering, SessionActivity, ToolDisclosure, ToolPolicy}
  alias SalixAgent.Tools.{CftBridge, TeamWorkspaceAdmin}

  test "BillingAvailability.error/1 passes through exhaustion_scope, billing_account_id, settlement, and derives workspace_id from ba_team_ws_*" do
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
             "billing_account_id" => "ba_team_ws_wsp_team_1",
             "exhaustion_scope" => "team_member_cap",
             "workspace_id" => "wsp_team_1"
           }

    assert err["retryable"] == false
    assert err["message"] =~ "organization admin"

    default_settlement_err =
      BillingAvailability.error(%{
        reason: "insufficient_credits",
        billing_account_id: "comma-ba-wsp_1",
        settlement: nil
      })

    assert default_settlement_err["funding"] == %{
             "billing_account_id" => "comma-ba-wsp_1",
             "settlement" => "default"
           }

    deduct_err =
      BillingAvailability.error(%{
        reason: "insufficient_credits",
        billing_account_id: "comma-ba-wsp_1",
        settlement: "deduct"
      })

    assert deduct_err["funding"] == %{
             "billing_account_id" => "comma-ba-wsp_1",
             "settlement" => "deduct"
           }

    pool_err =
      BillingAvailability.error(%{
        reason: "insufficient_credits",
        exhaustion_scope: :team_pool
      })

    assert pool_err["reason"] == "insufficient_credits"
    assert pool_err["exhaustion_scope"] == "team_pool"
    assert pool_err["message"] =~ "credit pool is exhausted"
  end

  test "SessionActivity projects team workspace exhaustion_scope, workspace_id, billing_account_id, and settlement" do
    projected =
      SessionActivity.project(%{
        "session_id" => "ses_1",
        "status" => "failed",
        "issue" => "insufficient_credits",
        "funding" => %{
          "exhaustion_scope" => "team_member_cap",
          "workspace_id" => "wsp_team_1",
          "billing_account_id" => "ba_team_ws_wsp_team_1",
          "settlement" => "deduct"
        },
        "updated_at" => 1_700_000_000
      })

    assert projected["state"] == "error"
    assert projected["issue"] == "insufficient_credits"
    assert projected["status"] =~ "monthly team workspace credit limit reached"

    assert projected["issue_detail"] == %{
             "exhaustion_scope" => "team_member_cap",
             "workspace_id" => "wsp_team_1",
             "billing_account_id" => "ba_team_ws_wsp_team_1",
             "settlement" => "deduct"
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

  test "team_workspace.* tools are listed only in an active Team Workspace and fail closed without an adapter" do
    prev = SystemsRuntime.get_env(:salix_agent, :team_workspace_admin_adapter_mod)

    on_exit(fn ->
      if prev,
        do: SystemsRuntime.put_env(:salix_agent, :team_workspace_admin_adapter_mod, prev),
        else: SystemsRuntime.delete_env(:salix_agent, :team_workspace_admin_adapter_mod)
    end)

    names = fn ctx ->
      disclosure =
        ToolDisclosure.materialize_static("router", :internal, ctx)
        |> Map.put("workspace_kind", ctx[:workspace_kind])

      {disclosure["tools"]
       |> Enum.map(& &1["name"])
       |> Enum.filter(&(&1 =~ ~r/^team_workspace\./)),
       ToolPolicy.session_prompt("router", %{}, nil, :internal, disclosure, %{})}
    end

    {active, active_prompt} =
      names.(%{workspace_kind: "team", org_id: "org_1", workspace_status: "active"})

    assert "team_workspace.overview" in active
    assert "team_workspace.remove_member" in active
    assert "team_workspace.update_models" in active
    assert active_prompt =~ "team_workspace.list_members"

    for ctx <- [
          %{workspace_kind: "team", org_id: "org_1", workspace_status: "suspended"},
          %{workspace_kind: "team", org_id: nil, workspace_status: "active"},
          %{workspace_kind: "standard", workspace_status: "active"},
          %{workspace_kind: "guest", workspace_status: "active"},
          %{workspace_kind: "unknown", org_id: "org_1", workspace_status: "active"}
        ] do
      {listed, prompt} = names.(ctx)
      assert listed == [], inspect(ctx)
      refute prompt =~ "team_workspace."
    end

    SystemsRuntime.delete_env(:salix_agent, :team_workspace_admin_adapter_mod)

    assert {:tool_failure, content, "bft_subsystem_unavailable", "user_reportable", _, []} =
             TeamWorkspaceAdmin.remove_member(%{"bft_user_id" => "u_1"}, %{})

    assert %{"code" => "bft_subsystem_unavailable"} = Jason.decode!(content)
  end

  # Owner decision, 2026-12-01: a Team Workspace runs only in the cloud. Its
  # agents get no tool that installs, reaches or configures a member's own
  # computer or its network; the sandbox's `env.*` tools stay.
  test "a Team Workspace's agents get no tool that reaches a member's own computer" do
    local =
      ~w(device.list device.get device.screens
         device.create_station_install_command device.ask_local_account device.use_local_account
         device.lan_discover device.lan_request device.lan_script device.lan_tcp_send
         device.secret_save device.secret_list device.secret_delete)

    for role <- ["router", "worker"] do
      names = fn kind ->
        role
        |> ToolDisclosure.materialize_static(:internal, %{workspace_kind: kind, org_id: "org_1"})
        |> Map.fetch!("tools")
        |> Enum.map(& &1["name"])
      end

      team = names.("team")
      standard = names.("standard")
      guest = names.("guest")
      standalone = names.(nil)
      unknown = names.("unknown")

      local_in_standard =
        Enum.filter(standard, &(&1 in local or String.starts_with?(&1, "station.")))

      assert local_in_standard != [], "#{role} has no local-computer tool to withhold"

      for allowed <- [guest, standalone] do
        assert Enum.filter(allowed, &(&1 in local or String.starts_with?(&1, "station."))) ==
                 local_in_standard
      end

      for denied <- [team, unknown] do
        assert Enum.filter(denied, &(&1 in local or String.starts_with?(&1, "station."))) == []
      end

      assert Enum.filter(standard, &String.starts_with?(&1, "env.")) ==
               Enum.filter(team, &String.starts_with?(&1, "env."))
    end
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

    defmodule FakePlatformRefusalMetering do
      @behaviour SalixAgent.LLMMetering

      def before_llm_call(_fact),
        do: {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}

      def after_llm_call(_fact), do: :ok
    end

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, FakePlatformRefusalMetering)

    assert {:error, refused} =
             LLMMetering.platform_admit(%{
               request_id: "req_plat_refused",
               billing_account_id: "comma-ba-wsp_plat"
             })

    assert refused.settlement == "deduct"
    assert refused.billing_account_id == "comma-ba-wsp_plat"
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

  test "Team Workspace prompts declare cloud-only boundary and omit local-computer guidance" do
    for role <- ["router", "worker"] do
      team_disclosure =
        ToolDisclosure.materialize_static(role, :internal, %{
          workspace_kind: "team",
          org_id: "org_1",
          workspace_status: "active"
        })
        |> Map.put("workspace_kind", "team")
        |> Map.put("org_id", "org_1")
        |> Map.put("workspace_status", "active")
        |> Map.put("cloud_vm_retired", true)

      std_disclosure =
        ToolDisclosure.materialize_static(role, :internal, %{workspace_kind: "standard"})
        |> Map.put("workspace_kind", "standard")
        |> Map.put("cloud_vm_retired", true)

      team_prompt = ToolPolicy.session_prompt(role, %{}, nil, :internal, team_disclosure, %{})
      std_prompt = ToolPolicy.session_prompt(role, %{}, nil, :internal, std_disclosure, %{})

      assert team_prompt =~ "organization-managed Team Workspace"
      assert team_prompt =~ "runs only in the cloud"
      assert team_prompt =~ "Never tell the person to install or open the Comma desktop app"
      refute team_prompt =~ "station.list lists the workspace's Stations"
      refute team_prompt =~ "opening the Comma desktop app lets you retry from their computer"
      refute team_prompt =~ "## Showing a screen"
      refute team_prompt =~ "Attached local files on the sender's computer:"
      refute team_prompt =~ "stillfail_stations"

      refute std_prompt =~ "organization-managed Team Workspace"
      assert std_prompt =~ "station.list lists the workspace's Stations"
      assert std_prompt =~ "opening the Comma desktop app lets you retry from their computer"
    end
  end

  test "Team Workspace skill prompt section omits local-computer built-in skills but keeps comma-settings" do
    {:ok, %{skills: skills}} = SalixAgent.BuiltinSkills.snapshot()
    sorted = skills |> Map.values() |> Enum.sort_by(&(&1["skill_id"] || ""))

    team_grants =
      SalixAgent.WorkspacePolicy.tool_grants(%{workspace_kind: "team", org_id: "org_1"})

    std_grants = SalixAgent.WorkspacePolicy.tool_grants(%{workspace_kind: "standard"})

    team_section =
      SalixAgent.SkillProjection.render_prompt_section(sorted,
        role: "router",
        workspace_grants: team_grants
      )

    std_section =
      SalixAgent.SkillProjection.render_prompt_section(sorted,
        role: "router",
        workspace_grants: std_grants
      )

    for local_skill <-
          ~w(connect-device comma-client computer-use show-screen shared-screen browser-use) do
      assert std_section =~ local_skill, "Expected #{local_skill} in standard workspace"
      refute team_section =~ local_skill, "Expected #{local_skill} omitted in team workspace"
    end

    worker_team_section =
      SalixAgent.SkillProjection.render_prompt_section(sorted,
        role: "worker",
        workspace_grants: team_grants
      )

    worker_std_section =
      SalixAgent.SkillProjection.render_prompt_section(sorted,
        role: "worker",
        workspace_grants: std_grants
      )

    for local_worker_skill <- ~w(comma-client computer-use show-screen shared-screen browser-use) do
      assert worker_std_section =~ local_worker_skill
      refute worker_team_section =~ local_worker_skill
    end

    for miniskill <- ~w(home-gateway lan-printer apple-pim) do
      assert skills[miniskill]["workspace_capability"] == :local_computers
    end

    assert team_section =~ "comma-settings"
  end
end
